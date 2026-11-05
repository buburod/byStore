# SideSign source architecture and integration audit

Audit date: 2026-11-05 (Europe/Lisbon).

- **SideSign:** [SideStore/SideSign](https://github.com/SideStore/SideSign), detached HEAD
  `752d1ef602aa792a432ffa1e71646dc1ecf7363c`, clean.
- **Official consumer:** [SideStore/SideStore](https://github.com/SideStore/SideStore), `develop` at
  `cd260851ae99bf1fc946b123db24e89c8cd21dc6`, clean.
- **byStore baseline:** `dev` at `2a0a5b7abd6be07e53ae70923a50a1b0ded2a264`; pre-existing untracked `.idea/` preserved.
- **Scope:** source inspection and documentation only. No application builds, resolution/indexing, dependency installs,
  real signing, Apple authentication, certificate/profile mutations, device operations, staging, commits or pushes.
- **Evidence:** **Verified** means inspected code establishes the claim; **Inferred** identifies a conclusion;
  **Unverified** needs more source or execution; **Not found** records a scoped negative search.
-
**Navigation:** [ecosystem inventory](../REF.md), [SideStore architecture](SIDESTORE.md), [CodeSignKit internals](CODESIGNKIT.md).
Evidence IDs link to the pinned file/symbol index in section 27. `S` = SideSign, `T` = official SideStore, `D` =
dependency boundary.

## Research progress

- [x] A — Repository, manifest, targets, test source and public surface.
- [x] B — Signer, archive and internal architecture.
- [x] C — Official SideStore call chains and usage classification.
- [x] D — Identity, profiles, entitlements, crypto contracts, errors and security.
- [x] E — Minimal subset and conceptual byStore boundary.
- [x] F — Final document and cross-links.
- [x] G — Reference, diagram and repository integrity checks.

## 1. Executive technical overview

**Verified:** SideSign is a Swift library combining three separable service areas: Apple account/developer-service
clients,
bundle/profile/certificate models, and local archive/signing façades. Its main app signer is a small coordinator over
CodeSignKit. It takes an already prepared `.app` directory, a key-bearing identity and an array of profiles, modifies
that
directory in place, then returns `Void` or throws. It does not itself perform an end-to-end IPA download/install/refresh
transaction. [S01] [S02] [S03]

| Responsibility       | Actual boundary                                                                                  | Relevant inputs and outputs                                                |
|----------------------|--------------------------------------------------------------------------------------------------|----------------------------------------------------------------------------|
| Apple authentication | SideSign `DeveloperPortal.authenticate` plus GSACryptoKit and caller callbacks                   | Apple ID/password, anisette, Xcode identity → `AuthSession`                |
| Certificate issuance | SideSign generates a CSR/key via CodeSignKit and submits the CSR to Apple                        | Machine name, team/session/type → `KeyStore`; Apple issues the certificate |
| Provisioning         | SideSign sends App ID/group/device/profile requests; SideStore decides policy and ordering       | Session/team and authorized identifiers → profile bytes/models             |
| IPA preparation      | SideSign supplies separate ZIP/plist/bundle APIs; SideStore owns download, staging and mutations | IPA → staged app; prepared signed app → optional IPA                       |
| Code signing         | `AppBundleSigner` derives profile entitlements and delegates to `CodeSigner.sign`                | Mutable app tree, key and profiles → same signed tree                      |
| Installation         | SideStore invokes Minimuxer/device services                                                      | Signed IPA/tree → device-side result; absent from SideSign                 |
| Normal refresh       | SideStore obtains fresh profiles through SideSign, then installs them through Minimuxer          | Profile-only path; no app signer/ZIP step                                  |

The static library exposes account/anisette functions even if a consumer needs only local signing; the manifest has no
feature flag that removes those dependency edges. Package reuse and runtime use are different questions. [S01] [T01]

The most consequential verified limitations are:

1. Profile lookup falls back to the first supplied profile; team/key/profile/device consistency is not established by
   the signer.
2. Entitlements are filtered profile values, not a generic merge of requested entitlements.
3. P12 export accepts a password but the pinned CodeSignKit builder does not use it: its output contains an unencrypted
   key bag.
4. ZIP extraction has no destination-containment check; per-entry allocations and ZIP32 conversions have no exposed size
   policy.
5. The signer performs no independent signature verification or rollback. A nonthrowing return is not device acceptance.
6. Native ODA library SHA-256 mismatch is logged and extraction proceeds.

These are source findings, not claims of observed exploitability, tested signing failure or runtime acceptance.
Sections 9, 17, 20 and 21 distinguish the relevant checks and missing guarantees.

## 2. Repository and module structure

```text
SideSign/
├── Package.swift, Package.resolved       products, target/dependency graph and locked revisions
├── README.md                            usage, attribution and GPL-3.0 declaration
├── build.sh, sample-usages.sh            CLI build and example invocations
├── Sources/                             single SideSign library target
│   ├── CodeSigning/CodeSignerAPI.swift   signing protocol and AppBundleSigner
│   ├── Archiver/                        Swift ZIP engine and FileManager façade
│   ├── Certificates/                    certificate/P12 adapters to CodeSignKit
│   ├── DeveloperPortal/                 auth, transports, teams/certs/devices/IDs/groups/profiles
│   ├── Anisette/                        provider orchestration, ODA acquisition and remote adapter
│   ├── Models/                          values, parsing, errors, entitlement/feature tables
│   ├── Compatibility.swift              ALT aliases, adapters, callbacks and Objective-C bridges
│   ├── Constants.swift, SideSignHeaders.swift
│   ├── Logging.swift                    always-on debug and gated verbose output
│   └── SideSign.swift                   network/platform compatibility helpers
├── CLI/                                 separately compiled SideSignCLI executable target
│   ├── main.swift, PortalCommandsParser.swift
│   ├── CommandContext.swift, CommandHandler.swift
│   ├── SessionManager.swift, DeviceDataManager.swift
│   └── SecureInput.swift
└── Tests/SideSignTests/SideSignTests.swift
```

These directories are organizational boundaries, not independent Swift modules. `Compatibility.swift` aliases
`ALTSigner` to `AppBundleSigner`, `ALTCertificate` to `KeyStore`, `ALTApplication` to `AppBundle` and
`ALTAppleAPI` to `DeveloperPortal`. Following those aliases explains SideStore's integration without introducing
an additional AltSign framework. `X509Certificate` is re-exported from CodeSignKit and extended with portal
metadata. [S04] [S08]

## 3. Build system and package configuration

**Verified manifest:** Swift tools 6.0, Swift language mode 6, GNU C11 declaration. Supported minimums are iOS 15,
macOS 12, tvOS 15, watchOS 8 and visionOS 1. These declarations are not proof that all targets/dependencies work on
every
listed platform. AnisetteKit separately declares only iOS 15/macOS 12. [S01] [D03]

| Product/target                     | Integration and build content                                                               |
|------------------------------------|---------------------------------------------------------------------------------------------|
| `SideSign` static library          | Target `SideSign`, path `Sources`; used by SideStore's local Swift package reference        |
| `SideSign-Dynamic` dynamic library | Same target, alternative linkage; no evidence SideStore selects it                          |
| `sidesign` executable              | Target `SideSignCLI`, path `CLI`; depends on SideSign plus crypto/signing/anisette products |
| `SideSignTests`                    | Swift Testing target; source coverage described in section 26                               |

SideSign declares five package dependencies, links `libdeflate`, `Crypto`, AnisetteKit, CodeSignKit and GSACryptoKit,
and
has no native source target, direct binary target, processed resources, explicit linker frameworks or unsafe build flags
in its own manifest. Native dependencies arrive through libdeflate C and AnisetteKit
C++17/Unicorn. [S01] [D01] [D02] [D03] [D04]

`build.sh` runs release `swift build --product sidesign`, discovers the binary path, copies the executable to the repo
root and logs output. It was read, not executed. `sample-usages.sh` is an example-command collection, not a test suite.
Neither script is needed in an installed iOS app. [S37]

Conditional code includes FoundationNetworking/continuation wrappers off Darwin; Darwin/Android/Bionic/Glibc/Musl
permission helpers; UIKit/AppKit icons; Darwin Objective-C bridges; and Windows HTTP status ABI workarounds.
On Windows an out-of-range status can be treated as success/200. That workaround is not an iOS HTTP
guarantee. [S04] [S12] [S14]

**Integration concerns:** mutable branch constraints must remain locked; the single library target carries auth/ODA
dependencies even for local signing; native archives and runtime ODA bytes require separate provenance review;
Sendable annotations do not prove filesystem/cache concurrency safety. No resolver or compiler was invoked.

## 4. Public API inventory and contracts

The tables inventory the public surface by coherent family. Value-model Codable/Hashable/Identifiable implementations
provide serialization/comparison, not additional authorization. Methods in `public extension` blocks are public even
when the individual declaration omits `public`. CLI types belong to a separate executable module. [S01] [S04]

### 4.1 Local signing, identity, bundle and archive APIs

| API/symbol                                                                            | Location | Contract: inputs → outputs, failure and ownership                                                                                                                      | SideStore use                                           |
|---------------------------------------------------------------------------------------|----------|------------------------------------------------------------------------------------------------------------------------------------------------------------------------|---------------------------------------------------------|
| `CodeSignerAPI`                                                                       | S02      | Sendable protocol exposing `team`, `keyStore` and async throwing `signApp(at:provisioningProfiles:progress:)`; convenience overload omits progress                     | Concrete ALTSigner used; no consumer substitution found |
| `AppBundleSigner.init(team:keyStore:)` / compatibility `init(team:certificate:)`      | S02/S04  | Stores values; no validation or resource acquisition at init                                                                                                           | Direct in ResignAppOperation                            |
| `AppBundleSigner.signApp`                                                             | S02      | Prepared app URL + profiles → in-place mutation/`Void`; SignerError, profile I/O, serialization and CodeSignKit errors propagate                                       | Direct; progress nil                                    |
| `KeyStore.init(certificate:privateKey:password:)` / `init(x509:privateKey:password:)` | S05/S04  | Associates certificate/Data/password without matching them; caller owns persistence and lifetime                                                                       | Creation/import/active identity                         |
| `KeyStore.init(p12Data:password:)` / no-password overload                             | S05/S04  | P12 → extracted cert/key; wraps extraction errors as `decryptionFailed` and invalid cert as `invalidData`                                                              | Import, restore, active/cached identities               |
| `KeyStore.exportP12(password:)`                                                       | S05      | Cert/key → PFX Data; optional argument forwarded; builder ignores it at pinned dependency                                                                              | Signing and certificate storage/export                  |
| `p12Data`, `encryptedP12Data`, `unencryptedP12Data`                                   | S04      | Compatibility export helpers; `p12Data` uses `try?` and returns empty Data on failure                                                                                  | Direct; names do not establish encryption               |
| `PKCS12Parser.extract/create/extractUnencrypted/createUnencrypted`                    | S06      | Data adapters to CodeSignKit; extract discards intermediates; CertificateError wrapping                                                                                | Indirect through KeyStore                               |
| `CertificateParser.extractDER/extractX509/parseCertificate`                           | S07      | PEM/DER conversion, optional metadata tuple; not certificate trust validation                                                                                          | X509/certificate inspection                             |
| `CertificateRequest.init(machineName:)`                                               | S09      | Generates CSR PEM and private-key PEM via CSRBuilder; propagates dependency errors                                                                                     | Indirect through addCertificate                         |
| `X509Certificate` extension/metadata                                                  | S08      | Re-exported certificate, metadata enum/subscript, endpoint enum, data/metadata initializers, serial/name/date aliases                                                  | Broad direct use                                        |
| `AppBundle.init?(fileURL:)`                                                           | S03      | Requires Foundation Bundle, readable plist and bundle ID; stores metadata snapshot; embedded profile parse optional                                                    | Download/stage/installed-app models                     |
| `appExtensions`, `entitlements`, `allAppBundles/allEntitlements`                      | S03      | Direct PlugIns appex discovery; executable entitlement parsing via MachOParser; parse failure becomes empty dictionary                                                 | Provisioning and signer                                 |
| `writeInfoPlist/updateInfoPlist`, lookup helpers, `dumpMachOInfo`                     | S03      | File mutation or metadata lookup/diagnostics; write throws, dump returns diagnostic text on failures                                                                   | Plist/UI/diagnostics; not required for core signing     |
| `InfoPlistParser` initializers                                                        | S10      | Dictionary, Any dictionary, Data, plistURL or bundleURL; Any conversion can silently produce empty dictionary; throwing reads distinguish missing plist/invalid format | Preparation and advanced editors                        |
| `set/merge/deepMerge/shallowMerge`, `toXMLData/toJSONData/write`                      | S10      | Explicit metadata transform/serialize; deep merge combines dictionaries, otherwise source replaces value; write atomic                                                 | Direct metadata editing                                 |
| `sanitizeBundleID/resolveInfoPlistURL`                                                | S10      | Sanitize allowed characters/dots; direct Info.plist then Contents/Info.plist fallback; not provisioning authorization                                                  | Customization and parser paths                          |
| `Archive.Entry`                                                                       | S11      | Immutable entry fields and directory/mode accessors; explicit initializer                                                                                              | Indirect ZIP reader                                     |
| `Archive.Reader.open` and cursor APIs                                                 | S11      | Opens FileHandle, parses ZIP catalog; cursor methods, `entries`, `readCurrentFile`, `extractCurrentFile`; closes on deinit                                             | Indirect app extraction                                 |
| `Archive.Writer.create/setCompressLevel/addFile/writeFile/close`                      | S11      | Mutable FileHandle writer; overwrites destination; caller must close to receive finalization errors; deinit uses `try?`                                                | Indirect packaging/backup                               |
| `FileManager.unzipArchive/unzipAppBundle` and `toDirectory` alias                     | S12      | Extract caller archive/destination; app helper moves first Payload .app and deletes Payload                                                                            | Direct download/SideBackup/resource browser             |
| `FileManager.CompressionLevel`                                                        | S12      | Raw Int16/literal type, none=0/fastest=1/standard=6/maximum=9; no façade range validation                                                                              | none for IPA, standard for directory ZIP                |
| `FileManager.zipAppBundle/zipDirectory`                                               | S12      | App → sibling IPA; arbitrary dir → explicit ZIP destination; differing close behavior                                                                                  | Direct install/export and optional backups              |

### 4.2 DeveloperPortal methods

`DeveloperPortalAPI` is the Sendable injection seam; `DeveloperPortal.shared` and
`init(session:customHeaders:)` are the concrete implementations. The class stores an injectable URLSession and locks
reads/writes of `customHeaders`. Every method below is async throwing except the compatibility callback adapters.
Session and team values are supplied by the caller, not pulled from an internal Keychain. [S15]

| API family and exact method names                                           | Contract and errors                                                                                                                              | Official consumer                                                 |
|-----------------------------------------------------------------------------|--------------------------------------------------------------------------------------------------------------------------------------------------|-------------------------------------------------------------------|
| `authenticate` overloads                                                    | Apple ID/password, anisette, Xcode version, optional machinePassword, repair and 2FA handlers → AuthSession; handshake/server/auth/cancel errors | SignInOperation → AuthManager → DeveloperPortalProxyWithAuth      |
| `sendAuthenticationRequest`                                                 | Public because of public extension; arbitrary request parameters + anisette → response dictionary after status parsing; transport/ServerError    | Indirect auth/token/auth-device calls; no direct app call located |
| `fetchAccount`                                                              | Session → Account; rejects missing developer record                                                                                              | Authentication/restore                                            |
| `fetchTeams`                                                                | Account/session → teams with account attached; empty list throws noTeams                                                                         | Sign-in/team selection                                            |
| `fetchCertificates/addCertificate/revokeCertificate`                        | Team/session → cert list; CSR issuance → KeyStore; delete → Bool; free/paid guard, CSR/max-cert/server errors                                    | CertificateProvisioningFlow and advanced portal UI                |
| `fetchDevices/registerDevice/updateDevice/disableDevice/deleteDevice`       | Team/session and device values → filtered list/device/Bool; names, UDID and optional portal deviceId mapped into requests                        | DeviceRegistrationFlow; management UI                             |
| `fetchAppIDs/addAppID/updateAppID/deleteAppID`                              | Team/session + AppID/name/ID/features → model/list/Bool; result-code mapping for unavailable ID and quota                                        | Provisioning, sync, App IDs and management UI                     |
| `fetchAppGroups/addAppGroup/updateAppGroup/assignAppGroups/deleteAppGroup`  | Team/session + logical group/portal group IDs → models; assign uses portal groupID, not group string                                             | Provisioning and advanced UI                                      |
| `listProvisioningProfiles`                                                  | Team/session and includeTeamProfiles → ListedProvisioningProfile metadata                                                                        | Advanced UI/manual profile branch                                 |
| `createProvisioningProfile/updateProvisioningProfile`                       | AppID, certIDs/deviceIDs, name, type/subPlatform/distributionType → decoded profile; overloads map ProfileType or default limited                | Advanced management UI                                            |
| `downloadProvisioningProfile(profileID:...)`                                | Explicit persisted profile ID → profile bytes/model                                                                                              | Advanced UI/manual profile branch                                 |
| `downloadProvisioningProfile(for:isTeamProfile:subPlatform:deviceType:...)` | Team-profile generation endpoint by default; manual branch lists/matches/downloads existing profile; ProfileType overload maps parameters        | Core provisioning/refresh and advanced UI                         |
| `deleteProvisioningProfile`                                                 | Profile ID/team/session → Bool if request succeeds                                                                                               | Advanced UI                                                       |
| `fetchAuthDevices/removeAuthDevice`                                         | Apple-account trusted-device endpoints with idmsa → GrandSlam fallback; not developer registered-device APIs                                     | No app wrapper/call found; used by CLI                            |

All raw transport failures can escape as Foundation errors. Developer result-code handlers map selected codes, not every
server failure, into `DeveloperPortalError`. Empty model arrays and fallback-to-input models in update methods are not
proof Apple returned a fresh full record. [S15] [S16] [S17] [S18] [S19] [S20] [S21] [S22] [S23]

### 4.3 Public data/configuration, anisette and compatibility surface

| Public types/APIs                                                                                                                           | Purpose, lifecycle and SideStore usage                                                                                                                                                    |
|---------------------------------------------------------------------------------------------------------------------------------------------|-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `Account`, `Team/TeamType`                                                                                                                  | Codable identity/team values; explicit initializers and custom team decode; local free/paid feature tables. Team/account persistence remains in SideStore                                 |
| `Device/DeviceType`, `AuthDevice`, `DeviceData`                                                                                             | Registered-device value/OptionSet, trusted-account device DTO, anisette identifier/blob value; constructors do not contact a device                                                       |
| `AppID` (including `copy`), `AppGroup`                                                                                                      | Portal identifiers/features/groups; explicit/Codable construction; consumed by provisioning and management                                                                                |
| `CertificateType/Category`, `ProfileType/Category`, `ProfileManagementStyle`                                                                | Raw/argument initializers, cases, display/free/paid/category/platform/distribution mappings; policy tables, not issuance proof                                                            |
| `ProvisioningProfile`                                                                                                                       | Explicit fields/data constructor, throwing Data/URL constructors, Codable serialization, computed entitlements/certificates. Fields can be manually constructed independently of raw data |
| `ListedProvisioningProfile`, `AppIDPayload`, `ListedProfileResponse`, `DownloadedProfileDetails`, `ProfileResponse`                         | Profile wire/metadata APIs; explicit metadata constructors where declared, decoder initializers; downloaded details convert bytes and set portal identifier                               |
| `Entitlement/EntitlementValueType`, `Feature`                                                                                               | Raw/string-literal constructors, constants, free/paid sets, display/value/default-template helpers, Feature(entitlement:) mapping; no automatic signing grant                             |
| `Session/AuthSession`                                                                                                                       | Mutable Codable session with token/anisette/Xcode/optional machinePassword and dates; `isValid` checks date only and returns true if expiry absent; no network validation                 |
| `TrustedPhoneNumber`, `TwoFactorDeliveryMode/Request/Response`, `AccountRepairDecision`                                                     | Public UI callback values; constructors/accessors; caller displays prompt and supplies response, or cancels                                                                               |
| `ClientPayload/SRPInitRequest/SRPCompleteRequest/AppTokensRequest/GrandSlamStatus/GrandSlamAuthResponse/AssignAppGroupsRequest`             | Public Codable request/response DTOs. Core auth builds dictionaries instead; do not treat unused DTO encoding as its wire contract                                                        |
| `SideSignHeaders` and nested `GrandSlam/AppleAuth/DeveloperServices`                                                                        | Codable mutable header configuration with default constructors; SideStore persists it in sidesign-config.json and applies shared portal settings                                          |
| `Constants` namespaces and public result/status constants                                                                                   | Endpoint/client/protocol/timeouts/CLI storage defaults; implementation/version coupling, no runtime settings store                                                                        |
| `AnisetteMode`                                                                                                                              | remote server, localODA paths, remoteODA source/fallback choices; selecting one does not fetch data until a manager method runs                                                           |
| `ODAInfo/ODAValue/AnisetteServerItem/AnisetteServerData`                                                                                    | Codable metadata and server lists, explicit/decoder initializers, optional inline Base64 or URL and SHA; supplied by remote metadata/UI                                                   |
| `AnisetteData`                                                                                                                              | Eleven required request-header values, aliases and conversion to AnisetteRequestHeaders; owned by caller/session                                                                          |
| `AnisetteDataManager`                                                                                                                       | Shared or explicit baseDirectory/mode instance; local/remote/provisioning directories, readiness, cache clear, mode setter; mutable unchecked-Sendable class                              |
| `validateLibrariesExist/validateServer/validateAndCreateAnisetteData/parseAnisetteData/safeTimeZoneAbbreviation/toHTTPHeaders`              | File presence, remote probe or header conversion checks; not Apple authorization validation                                                                                               |
| `fetchAnisetteData/fetchAnisetteDataWithFailover`                                                                                           | identifier, optional ADI blob/headers/callbacks → AnisetteData plus optional new blob; SideStore persists returned blob                                                                   |
| `fetchServerList/fetchODAInfo/downloadAndCacheLibs/setupFromRemote/ensureProviderLoaded`                                                    | Metadata/network/files/provider lifecycle; throwing I/O/network/Anisette errors; conditional ODA setup in SideStore                                                                       |
| `RemoteAnisetteDataProvider`                                                                                                                | AnisetteKit provider implementation; init(serverURL:), requiresLocalLibraries=false, getAnisetteHeaders/startProvision/endProvision; V3 HTTP/WebSocket with V1 GET fallback               |
| `SideSignLogging.setLogging`, `debugLog/verboseLog/sanitizeHeadersForLogging`                                                               | Global diagnostic output; verbose flag also configures AnisetteKit. Debug logging always prints; sanitizer masks selected headers only                                                    |
| `DeveloperPortalError/ServerError/SignerError/CertificateError/AnisetteError/Archive.Error`                                                 | Typed error values and localized descriptions; raw payloads can be retained in ServerError                                                                                                |
| `HTTPURLResponse.isSuccess/safeStatusCode` and non-Darwin `URLSession.data(for:)`                                                           | Foundation compatibility APIs; platform behavior differs                                                                                                                                  |
| ALT aliases, NSError domains/SignerError.Code, entitlement-key dictionary subscript, Data.isPKCS12, icon and OperatingSystemVersion helpers | Compatibility surface, not extra implementation libraries; isPKCS12 only checks ASN.1 outer SEQUENCE tag                                                                                  |
| Completion-handler portal overloads                                                                                                         | Spawn an unstructured Task then call completion with result/error; no returned task handle/cancel interface                                                                               |

Sources for model members and aliases are enumerated in section 27; all library source files are covered there.
Private transport DTOs in `DeveloperPortalResponses.swift` are not promoted to public APIs by being in the same file.
The public initializers construct values; implicit Codable/Equatable conformances do not add key matching or trust
checks.

### 4.4 Separate CLI public surface and persistence

The executable module exposes CommandHandler groups for sign, verify, display, profile, extensions, archive,
remove-signature, P12, CSR, anisette, portal and auth commands. CommandContext defines CLIError, SignContext,
VerifyContext, InspectContext, ProfileContext, ExtensionsContext, ArchiveContext, RemoveSignatureContext, P12Context,
CSRContext, AnisetteContext, PortalOptions, PortalLoginOptions, PortalDeviceOptions, PortalCertOptions,
PortalAppIDOptions, PortalAppGroupOptions, PortalProfileOptions, PortalAuthDeviceOptions and PortalRequestContext.
These are public executable-module argument values with explicit initializers, not APIs imported into SideStore's
library target. PortalCommandsParser parses common options and devices/certs/IDs/groups/profiles into those requests;
invalid input is represented by CLIError. [S36]

| CLI subsystem                                                           | Contract and lifetime                                                                                                                                                                         |
|-------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| CommandHandler.handleSign                                               | Reads identity/profile files; uses a UUID workdir for IPA; .app input is changed in place; optional output path is copied afterward; direct binary path invokes CodeSignKit separately        |
| handleVerify/display/profile/extensions/archive/removeSignature/P12/CSR | Developer inspection/file utilities; no UI/device-service installer; verifier is an explicit command rather than an automatic post-sign step                                                  |
| SessionManager                                                          | Public default-directory/URL, url/hasSession/listSessions, setActiveSession overloads, save/load/clear; AuthSession JSON persisted to caller/default path                                     |
| SessionManager password mode                                            | AES-GCM plus PBKDF2-SHA256, 100000 rounds, 16-byte salt, 32-byte key; SS02 header + salt + nonce + tag + ciphertext                                                                           |
| SessionManager automatic mode                                           | SS01 header, HKDF-SHA256 key from username/hostname/domain and Linux machine-id when available; this is recoverable machine-derived material, not demonstrated secret hardware-backed storage |
| DeviceDataManager                                                       | url/hasData/save/load/clear/clearAll; binary-plist DeviceData under ADI1 header with password PBKDF2/AES-GCM; separate from PKCS#12 export                                                    |
| Storage errors/permissions                                              | SessionStorageError/DeviceDataError distinguish missing/corrupt/password/encryption errors; file writes atomic and POSIX 0600 attempted except Windows                                        |
| SecureInput                                                             | Attempts terminal echo suppression and restores it with defer; falls back to readLine if setup fails                                                                                          |

The implemented AES-GCM CLI storage does not repair or describe the P12 builder's password behavior.
SideStore uses its own Keychain/ADI managers, not these executable-target session files. No CLI was run.

## 5. Internal architecture and coupling

```mermaid
flowchart TD
    ST["Caller: staging, policy and secrets"] --> Signer["AppBundleSigner"]
    ST --> Portal["DeveloperPortal"]
    ST --> Zip["FileManager ZIP helpers"]
    Signer --> Models["AppBundle, KeyStore, ProvisioningProfile"]
    Models --> Inspect["CodeSignKit parsing adapters"]
    Signer --> CS["CodeSignKit CodeSigner"]
    CS --> Mach["MachOSigner, CMS and resource seal"]
    Zip --> Archive["Archive Reader and Writer"]
    Archive --> Deflate["libdeflate C"]
    Portal --> GSA["GSACryptoKit SRP and crypto"]
    Portal --> HTTP["URLSession and Apple services"]
    ST --> Ani["AnisetteDataManager"]
    Ani --> AK["AnisetteKit provider contract"]
    Ani --> Archive
```

**Verified:** The local signer has no portal dependency in its execution path: it consumes values and files.
The package graph still links the portal/anisette systems. Archive and signing are not one transactional object.
AppBundle snapshots Info.plist metadata but recomputes extensions and Mach-O entitlements on access; stale metadata is
possible if a caller retains a model across external file edits. SideStore reparses after its resigning
operation. [S02] [S03] [T02]

## 6. Complete local signing pipeline

The actual public entry is `AppBundleSigner.signApp(at:provisioningProfiles:progress:)`. The caller must already own the
work directory, identity and profiles. Steps such as extraction, choosing the identity, requesting profiles and changing
bundle IDs are outside this entry. [S02]

1. Parse `AppBundle(fileURL:)`; reject invalid Bundle/plist/ID as `SignerError.invalidApp`.
2. Define profile lookup: first exact `profile.bundleIdentifier == app.bundleIdentifier`, else `profiles.first`.
3. Prepare the main app. No profile throws `missingProvisioningProfile`. Start from the chosen profile's entitlements.
4. Read existing app Mach-O entitlements; failed extraction is an empty dictionary.
5. Filter profile keys as described in section 11; serialize final dictionary as XML.
6. Save XML by symlink-resolved bundle URL, then overwrite `embedded.mobileprovision` with raw selected profile bytes.
7. Repeat preparation for each directly discovered PlugIns appex. It is a Set; no deterministic preparation order is
   imposed. This is not a recursive provisioning-profile walk.
8. Export `keyStore.exportP12()` with default nil password to in-memory Data.
9. Call synchronous `CodeSigner.sign(appPath:keyData:entitlementProvider:progress:)`. No teamID/options/password
   override
   is passed; dependency defaults apply. `AppBundleSigner.team` is stored but not read to enforce signing consistency.
10. CodeSignKit collects nested targets, signs framework/loose code first, other bundle targets second, root app last.
11. Each entitlement callback maps a relative/absolute path to prepared XML or empty text using the ordered rules in
    section 11.
12. CodeSignKit writes CodeResources and signed executable data into the same tree, invoking progress after each target.
13. Return `Void` if no error escaped. Catch logs and rethrows. No signature verification, repackaging or rollback
    follows.

```mermaid
sequenceDiagram
    participant C as Caller
    participant S as AppBundleSigner
    participant A as AppBundle and profiles
    participant F as Mutable app tree
    participant K as KeyStore
    participant D as CodeSignKit
    C ->> S: signApp(app URL, profiles, optional Progress)
    S ->> A: parse app and direct extensions
    loop Main then direct extensions
        S ->> A: exact profile or first profile
        S ->> S: filter profile entitlements and serialize XML
        S ->> F: write embedded.mobileprovision
    end
    S ->> K: exportP12 without password argument
    K -->> S: PKCS12 Data
    S ->> D: sign root with entitlement callback
    loop Collected targets in delegated order
        D ->> S: entitlementProvider(path)
        S -->> D: XML or empty String
        D ->> F: resource seal and signed executable
        D ->> S: progress callback
    end
    D -->> S: return or throw
    S -->> C: Void or propagated error
```

**State transition:** prepared tree → profiles overwritten → nested code partially/fully signed → root signed.
Failure at any stage can leave earlier mutations. Atomic per-file writes do not form a transaction across the tree.
A caller should discard a failed staging directory rather than treating it as untouched input. That is a byStore
recommendation, not behavior implemented by SideSign.

## 7. IPA structure and processing

`FileManager.unzipAppBundle` first extracts every non-`__MACOSX` catalog entry into the supplied destination, lists
`Payload`, takes the first directory entry whose name ends in `.app` ignoring case, moves it beside Payload, and removes
the Payload directory. It does not impose exactly one app or validate the selected app before returning its URL.
Multiple Payload apps are therefore not preserved by this façade. Files outside Payload can remain in the destination,
but app packaging later includes only the selected app tree. [S12]

```mermaid
flowchart LR
    IPA["IPA ZIP"] --> Reader["ZIP catalog and entry extraction"]
    Reader --> Work["Caller destination with Payload"]
    Work --> Select["First Payload entry ending in .app"]
    Select --> App["Moved app beside Payload"]
    Select --> Drop["Remove Payload directory"]
    App --> Stage["Caller metadata and profile preparation"]
    Stage --> Sign["AppBundleSigner in-place mutation"]
    Sign --> Pack["zipAppBundle"]
    Pack --> Out["Sibling IPA containing Payload/app tree"]
```

| Object                                 | SideSign behavior                                                                                        |
|----------------------------------------|----------------------------------------------------------------------------------------------------------|
| Main app/Info.plist                    | AppBundle validates parseability/ID; signer does not rewrite its identifier                              |
| Direct PlugIns/*.appex                 | AppBundle Set discovery, separate profile/entitlement preparation                                        |
| Frameworks/dylibs/loose Mach-O         | Delegated recursive signing; no individual profile embedding by SideSign                                 |
| Watch/nested .app/XPC/resource bundles | Dependency may collect them, but SideSign does not prepare a separate profile map for these structures   |
| Existing embedded.mobileprovision      | Optional model parse at initialization; overwritten during preparation                                   |
| Existing signature files               | CodeSigner regenerates resources/signature data; SideStore separately removes _CodeSignature directories |
| Arbitrary payload resources            | ZIP engine extracts; code-resource rules decide sealing; no DRM removal/decryption in SideSign           |
| Output IPA                             | New archive of app contents; not a lossless rewrite of the input archive                                 |

`zipAppBundle` constructs `Payload/<app-name>/<relative path>` entries and returns `<app-name>.ipa` beside the app.
An existing sibling IPA is deleted. This output naming/overwrite policy belongs in caller staging, not an unconstrained
user input directory. Metadata and archive limitations are detailed in section 17.

## 8. Certificate and signing identity

**Verified:** `KeyStore` is a value containing a CodeSignKit X509Certificate, private-key Data and optional password.
The direct initializer does not parse or compare the public/private keys. Equality/hash combine certificate serial and
private-key bytes, not cryptographic proof of correspondence. Dynamic-member lookup exposes certificate metadata. [S05]

`CertificateParser.extractDER` recognizes PEM text by a BEGIN marker, delegates decoding to ASN1Helper, otherwise
returns the input Data. Its `boundaryKeyword` parameter is not used to enforce a PEM label. Successful byte conversion
is not successful certificate parsing; `extractX509`/`parseCertificate` additionally construct X509Certificate. [S07]

`CertificateRequest` constructs a fixed subject (US/CA/Los Angeles/SideSign, machineName as CN), then calls
`CSRBuilder.generate`. At the pinned dependency this generates RSA 2048 and signs the PKCS#10 request with SHA-256/
PKCS#1 v1.5, returning CSR and RSA private-key PEM. There is no external openssl/ldid subprocess in this
path. [S09] [D10]

`DeveloperPortal.addCertificate` rejects paid-only types for a free team, generates that request, chooses development
or distribution CSR endpoint based on `CertificateType.category` and submits csrContent/machineName/random machineId.
It takes a certificate directly from the response or fetches certificates and matches response serial/identifier.
The returned KeyStore combines that certificate with the newly generated private key. Certificate fetch alone returns
public X509 values and cannot recover another issuer's private key. Automatic revocation is not implemented by this
method; quota failure is surfaced for SideStore's user/policy flow. [S17] [T09]

```mermaid
flowchart TD
    Import["P12 bytes and optional import password"] --> Parse["SideSign PKCS12 adapter"]
    Parse --> KS["KeyStore: leaf certificate and private key"]
    CSR["CertificateRequest machine name"] --> Gen["CodeSignKit RSA key and CSR"]
    Gen --> Submit["DeveloperPortal CSR request"]
    Apple["Apple issuer"] --> Submit
    Submit --> KS
    KS --> Export["In-memory P12 export"]
    Export --> CMS["CodeSignKit CMS signer"]
    KS --> Caller["Caller-owned persistence and validation"]
```

The signer neither checks certificate expiry/revocation nor validates a chain, matches the profile's
DeveloperCertificates,
verifies team correspondence or confirms the device UDID. `AppBundleSigner.team` is not passed as CodeSignKit's teamID;
CodeSigner normally derives team ID from the signing certificate's organizational unit. These inputs must agree through
caller policy. SideStore supplies certificate selection, Keychain storage, portal/OCSP/running-install checks
separately;
these checks are not a complete mathematical key/cert pairing proof. [S02] [D05] [T06] [T10]

No library-wide secret storage or memory-zeroization API was found. Data/String copies and the exported P12 exist in
process memory; ARC release is not a demonstrated secure wipe.

## 9. PKCS#12 / P12 / PFX implementation

### 9.1 Import

`KeyStore(p12Data:password:)` → `SideSign.PKCS12Parser.extract` → `CodeSignKit.PKCS12Parser`.
Nil password becomes the empty string. The wrapper extracts only `leafCertificate.rawDER` and `privateKeyDER`,
dropping intermediate certificates and bag metadata. It has a fallback empty Data for absent key DER, although the
inspected dependency parser normally rejects absence of an RSA key or leaf certificate first. [S05] [S06] [D09]

The boundary inspection identified unencrypted data/key bags, shrouded key bags, PBES2/PBKDF2 CBC decryption,
PKCS#12 SHA-1/3DES and SHA-1/40-bit RC2 branches. PBES2 recognizes AES256-CBC and 3DES key lengths, otherwise uses
a 16-byte key/AES-CBC branch. This is not proof of support for every AES OID, PRF or PFX layout.
The parser's returned signing key is `_RSA.Signing.PrivateKey`; ECDSA P12 signing support is not established.
The PFX parsing path inspected does not verify MacData; malformed/wrong-password input can be reported as a generic
certificate/decryption failure. The [CodeSignKit audit](CODESIGNKIT.md#7-signing-identity-keys-and-pkcs12) now records
MacData, certificate/key selection and PBKDF2 parameter limits; independent cryptographic/interoperability validation
remains open. [D09]

### 9.2 Export — password is ineffective at this pin

`KeyStore.exportP12(password:)` → `SideSign.PKCS12Parser.create` → `PKCS12Builder.build`.
The SideSign wrapper passes the optional password, but the **entire pinned builder only declares that parameter and
never
reads it**. It writes a certificate CertBag and unencrypted private KeyBag inside Data ContentInfo/AuthenticatedSafe,
then a version-3 PFX. No password-based encryption or MacData is generated. [S05] [S06] [D09]

Therefore `encryptedP12Data(password:)`, SideStore `CertificateStore.export`, `CertificateManager.convert` and
`CertificateExporter.shareP12` do not establish encryption despite their names or comments. The same limitation affects
P12 material embedded in staged apps by EmbedSigningCertOperation and the self-app resign branch.
This is a verified source behavior with a sensitive-data consequence; no private identity was exported or
tested. [S04] [T06] [T17] [T20]

`KeyStore.password` retains the import value but `exportP12(password:)` uses its argument, default nil, rather than
automatically applying the stored password. The signing routine intentionally calls export without a password argument.
The distinction does not repair the ineffective builder. A byStore adapter must not offer encrypted export based on
this path until a separately reviewed implementation and independent validation establish encryption.

P12 parsing/export works in memory at this layer. The wrappers create no temporary P12 file; caller storage/export and
app-bundle embedding create persistent copies. Password/key bytes are not explicitly erased.
The convenience `p12Data` property suppresses export errors and substitutes empty Data; prefer throwing boundaries.

## 10. Provisioning profiles

**Verified parse contract:** `ProvisioningProfile(data:)` decodes bytes to UTF-8 text, scans from `<?xml` through
`</plist>`, parses a property-list dictionary, and requires Name, UUID, nonempty TeamIdentifier, TeamName, creation/
expiration dates and Entitlements. It derives bundleIdentifier by removing the prefix through the first dot in
`application-identifier`. ProvisionedDevices defaults to empty and LocalProvision to false. The original input bytes
are retained for embedding. It does not decode/verify the CMS envelope. Arbitrary binary-plist-only profile content is
not supported by this scanner; raw XML boundary behavior is not a general validated format guarantee. [S13]

Computed entitlements/certificates reparse raw data and return empty collections if parsing fails. Explicit-field and
Codable initializers can carry fields inconsistent with raw bytes; they are data constructors, not trust validators.
No expiry/device/certificate-membership check occurs in AppBundleSigner before embedding. [S02] [S13]

SideSign portal profiles are a different operation: `downloadProvisioningProfile(for:isTeamProfile:true:...)` requests
Apple's team-profile generation/download endpoint. With false, it lists manual profiles, matches by bundle identifier
or portal AppID identifier and downloads the matched persisted profile. Create/update APIs accept explicit cert/device
IDs and distributionType/subPlatform; default helpers use limited distribution. Device IDs are omitted for store/
developer-id paths under the code's conditions. ProfileType maps to these parameters; enum case availability is not a
demonstration that Apple issues that profile. [S18] [S30]

SideStore decides final App IDs, feature requests, group assignments, identity and extension policy, requests profiles,
and passes the resulting dictionary values to the signer. Main-profile override can intentionally reuse one profile.
SideSign's fallback neither expands a wildcard application identifier nor proves a reused profile authorizes an
extension.
Normal refresh uses the new raw profiles in Minimuxer; it does not invoke this embedding/signer code. [T01] [T03] [T14]

## 11. Entitlement transformation and callback routing

### 11.1 Exact per-bundle transform

Let P be the selected profile entitlements and A the current executable entitlements. The algorithm starts with a copy
of P,
iterates P's keys and applies these rules in order. [S02]

| Condition                                                                  | Output                                                                                                  |
|----------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------|
| Key is present in A and is not keychain-access-groups                      | Keep **P's value**, not A's value                                                                       |
| keychain-access-groups exists in A as [String]                             | For each app group, require a dot; replace prefix before first dot with selected profile.teamIdentifier |
| keychain-access-groups exists in A with another type                       | Log and keep P's original value                                                                         |
| Key absent in A, but application-identifier/team-identifier/get-task-allow | Keep P's value                                                                                          |
| Any other P key absent in A                                                | Remove it                                                                                               |
| Key in A but not P                                                         | Never added by this algorithm                                                                           |

No generic value merge, capability grant, arbitrary entitlement overlay, App Group string rewrite or explicit per-key
permission validation is performed. Existing entitlement extraction failure becomes A = empty; the retained profile keys
are then principally the three exceptions. A get-task-allow value can differ from the original app because the profile
value wins. Keychain groups with no dot throw invalidApp; otherwise only the prefix is changed.
App Groups and other retained capabilities use profile values, conditional on the original executable having their key.

```mermaid
flowchart LR
    Profile["Selected profile entitlements P"] --> Filter["Copy P and inspect keys"]
    Existing["Existing Mach-O entitlements A"] --> Filter
    Filter --> Keep["Keep profile values for keys present in A"]
    Filter --> Identity["Keep three identity/debug exceptions"]
    Filter --> Keychain["Rewrite app keychain-group team prefix"]
    Filter --> Remove["Drop other keys absent from A"]
    Keep --> XML["Serialized entitlement XML by bundle URL"]
    Identity --> XML
    Keychain --> XML
    XML --> Provider["Path callback to CodeSignKit"]
```

SideStore customization dictionaries feed feature and App Group provisioning in FetchProvisioningProfilesOperation.
Neither the inspected ResignAppOperation nor AppBundleSigner takes that dictionary as a direct final-entitlement
parameter. A newly requested profile capability can still be removed if its key is missing from A.
This is a source-established gap between customization/provisioning inputs and the final filter, not a tested statement
that all custom entitlements fail. [T03] [T13]

### 11.2 Ordered path routing

The callback trims whitespace, resolves absolute paths or root-relative paths and symlinks, then uses this precedence:

1. Empty path or exact root bundle → main XML.
2. First matching direct app extension → extension XML. A match includes exact extension directory, any descendant,
   same last component, or equal stem with path extension removed.
3. Framework path/substring → empty XML.
4. Dylib suffix/path extension → empty XML.
5. Any remaining descendant of root → main XML.
6. Otherwise → empty XML.

**Important qualification:** extension matching occurs *before* framework/dylib matching. A framework or dylib inside a
direct extension subtree therefore receives that extension's XML through this callback. The broad basename/stem
fallback also makes routing less strict than canonical path equality. Set iteration does not specify tie resolution
when multiple extension names satisfy the heuristic. [S02]

Prepared profiles cover only main/direct appex. A nested Watch app or other bundle collected by CodeSignKit can fall
through to main XML, or inherit extension XML by path, without a separately selected/embedded profile.
Do not describe this as complete Watch or arbitrary nested-app provisioning support.

## 12. Bundle identifier and Info.plist rewriting

**Verified division:** SideSign's library signer does not set CFBundleIdentifier, rewrite framework IDs, alter URL
schemes
or update BGTaskScheduler identifiers. It uses the identifiers already present in the app/plists and the selected
profile values. The CLI's handleSign has its own main-plist rewrite from flag/profile ID; that executable path is not
called by SideStore. [S02] [S36]

SideStore's `ResignAppOperation.prepareAppBundle` copies the target into its context's `App.app` staging directory,
updates open-app URL scheme entries, and optionally embeds the active certificate for the store app. Its `prepare`:
selects context/profile-derived bundle ID (including extension mapping), changes CFBundleIdentifier, rewrites
BGTaskSchedulerPermittedIdentifiers under the original/new prefix while deduplicating, removes DTXcode/DTXcodeBuild,
applies custom plist values except overriding CFBundleIdentifier, remaps file-provider group metadata against profile
App Groups, adds an installed-app UTI, writes XML plist and removes old _CodeSignature. It then prepares direct
extensions
and removes stale SC_Info/Manifest.plist replication paths. [T02]

Before this, FetchProvisioningProfilesOperation chooses a previous compatible resigned ID or appends the team suffix if
configured, requires extension IDs to have the parent prefix, preserves the extension suffix and registers/updates App
IDs and groups. This ordering is necessary: the bundle identity must already agree with the intended profile mapping
when AppBundleSigner runs. String replacement without that policy is not an equivalent rewrite implementation. [T03]

The separate PrepareAppExtensionBundleIDsOperation only builds a mapping when useMainProfile is true and both target
app and profiles[context.bundleIdentifier] are present. It keys the map by each original appex bundle ID and replaces
the
original parent string with the main profile's bundle ID. ResignAppOperation later looks up the map using the identifier
supplied to prepare, which its extension loop can already have rewritten. Mapping correctness under custom IDs therefore
needs an explicit fixture rather than an assumption that the two key spaces always coincide. [T03]

The App Group policy is also in SideStore: normally append "." + team.identifier to the requested group string.
A debug-only shortcut preserves a base-app group already containing the team ID. If the group without group. matches
the target/context bundle ID ignoring case but differs in exact case, choose "group." + appID.bundleIdentifier when
auto-fix is enabled, otherwise ask the user's mismatch handler to choose the corrected/original group. Raw unresolved
APP_GROUP_IDENTIFIER placeholders are rejected before group requests. These group policy transformations are not
implemented by SideSign's entitlement filter. [T03]

## 13. Mach-O signing integration

SideSign directly calls `MachOParser.entitlements`/inspection through AppBundle and `CodeSigner.sign` through its
signer.
It does not implement load-command writing, CodeDirectory construction, CMS construction or fat-slice rewriting.
The following boundary-level facts were checked in the exact CodeSignKit pin; the subsequent
[complete static CodeSignKit audit](CODESIGNKIT.md) extends these contracts and records internal limitations.
[D05] [D06] [D07] [D08]

```mermaid
flowchart TD
    Signer["SideSign: app path, P12 and XML callback"] --> CodeSigner["CodeSignKit CodeSigner.sign"]
    CodeSigner --> Target["Resolve bundle executable or loose Mach-O"]
    Target --> Resources["Info.plist and CodeResources bytes"]
    Target --> Mach["MachOSigner"]
    Resources --> Mach
    Mach --> Slices["Thin slice or FAT slice iteration"]
    Slices --> CD["SHA-256 CodeDirectory and special slots"]
    CD --> CMS["RSA SHA-256 CMS signer"]
    CMS --> Blob["SuperBlob and LC_CODE_SIGNATURE"]
    Blob --> Disk["Atomic executable replacement"]
```

The dependency entry resolves symlinks, uses MachOParser to locate/identify executables, derives bundle ID from plist
or executable name and team from explicit override/certificate OU/fallback existing binary, builds resource bytes,
then constructs MachOSigner with binary, identifiers, XML, Info.plist and CodeResources bytes. SideSign supplies none of
the optional low-level flags or custom team override. [D05]

The inspected MachOSigner branches on thin 32/64-bit and FAT/FAT64 magic/endian forms and iterates/reassembles FAT
slices.
Thin signing emits SHA-256 CodeDirectory data, XML and optional DER entitlements, requirements and CMS into a SuperBlob.
It uses a sizing pass before updating signature/load-command/linkedit fields and a final hashing/signing pass afterward.
ARM/ARM64 CPU-type checks select page shift 14; others use 12. Recognized headers are not a guarantee every CPU/layout
is safely supported. No slice is deliberately removed by SideSign. [D07]

CMS requires an RSA private key in the parsed P12; it builds SHA-256 signed attributes and signs with RSA PKCS#1 v1.5.
SideSign does not call ECDSA signing, ad-hoc signing, timestamp acquisition or SignatureVerifier in this app path.
The lower-level library has additional APIs; presence is not use.
The [deep audit](CODESIGNKIT.md#14-security-findings-and-classification)
now identifies incomplete special-slot/trust verification, FAT64 verifier/removal field mismatches, noncanonical DER
TRUE and active requirements-compiler constants. These belong to CodeSignKit, not SideSign's entitlement transform.
Structural/crypto correctness, fixes and Apple/device acceptance remain runtime validation gates. [D08]

## 14. Nested code signing and traversal

**Verified delegated order:** CodeSigner enumerates the entire app tree, canonicalizes/deduplicates target paths,
collects
recognized bundle directories and loose dynamic/Mach-O files, sorts by path depth within categories, then signs
frameworks/loose code, non-framework bundle targets and the main app. Equal-depth ordering is unspecified. [D05] [D06]

```mermaid
flowchart TD
    Walk["Recursive filesystem enumeration"] --> Loose["Framework directories, dylibs and loose Mach-O"]
    Walk --> Bundles["Recognized non-framework bundle directories"]
    Loose --> LSort["Sort deepest first within category"]
    Bundles --> BSort["Sort deepest first within category"]
    LSort --> LSign["Sign framework or executable targets"]
    LSign --> BSign
    BSort --> BSign["Sign appex and nested bundle targets"]
    BSign --> Root["Sign root application last"]
```

Recognized directory suffixes include app, appex, framework, bundle, xpc, xctest, octest, systemextension, plugin,
mdimporter, qlgenerator, action, prefpane and kext; framework/bundle/kext are in the first category; dylib/so and any
recognized Mach-O file are loose candidates. These are discovery rules, not a platform-support promise. Entries whose
own basename begins with a dot are skipped; the enumerator does not explicitly prune all their descendants.
A directory and its executable have distinct canonical paths and can both be collected; one signing pass per unique
binary is not guaranteed by this collection rule. [D05] [D06]

`signItem` returns without throwing if it cannot resolve an executable, treating it as resource/non-code content.
This also means explicit root-executable validation is not established by that dependency entry. **Inferred risk:** a
parseable bundle without a recognized main executable can reach a no-op target path; an adversarial
fixture is required to establish exact Foundation Bundle behavior and end-to-end outcome.

Inside-out order matters because parent resource seals are generated after child signatures mutate bytes.
The exact resource manifest format and full Apple equivalence are separate concerns. SideSign's direct-appex profile
coverage remains narrower than CodeSignKit's recursive discovery; arbitrary nested app/Watch cases need explicit
fixtures.

## 15. Resource sealing

SideSign does not directly write CodeResources. CodeSignKit `signItem` builds XML resource manifests for resolved bundle
targets before signing their executable and passes the same resource bytes to the Mach-O signer. [D05] [D06]

The boundary implementation enumerates candidate files under the canonical bundle root, excludes its own
_CodeSignature subtree, directories and its own executable, and computes SHA-1 and SHA-256 file hashes.
Rules/rules2 are selected by regex and highest weight; localization entries can be optional, and rules2 omits Info.plist
and PkgInfo because those have different treatment. The output includes files/files2/rules/rules2.
This inspected builder stores file hashes rather than a generic claim of Apple-equivalent nested-code requirement/
cdhash references. Nested contents can participate in parent enumeration. [D06]

Resource reads fall back through mapped/regular Data loads to empty Data on failure in the inspected dependency.
SideSign does not receive a separate resource-read validation report or perform post-sign modification detection.
The [CodeSignKit audit](CODESIGNKIT.md#11-resource-sealing-and-nested-signing) confirms these semantics and adds
containment, ordering and concurrency validation requirements; independent acceptance remains open.

## 16. Cryptographic operations actually reached

| Operation                                 | Actual implementation reached                                                | Evidence and limit                                                                  |
|-------------------------------------------|------------------------------------------------------------------------------|-------------------------------------------------------------------------------------|
| CSR key generation/request signing        | CodeSignKit CSRBuilder → CryptoExtras RSA2048, SHA256, PKCS#1 v1.5           | S09/D10; default generated type, not arbitrary EC issuance                          |
| X509/PEM/ASN.1 parsing                    | CodeSignKit X509Certificate/ASN1Helper via SideSign adapters                 | S07–S08; parsing is not trust validation                                            |
| PKCS#12 import                            | CodeSignKit parser, Crypto/CryptoExtras, ASN.1 helpers and CBC/PBE branches  | S06/D09; RSA extraction, no complete algorithm/interoperability proof               |
| PKCS#12 export                            | CodeSignKit PFX builder                                                      | S06/D09; unencrypted bags, unused password                                          |
| Mach-O CodeDirectory/special-slot hashing | CodeSignKit MachOSigner/CodeDirectoryBuilder                                 | D07; SHA256 in inspected signing path                                               |
| CMS signature                             | CodeSignKit CMSSigner → RSA SHA256/PKCS#1 v1.5                               | D08; no ECDSA path established                                                      |
| Resource seal                             | CodeSignKit CodeResourcesBuilder → SHA1 and SHA256                           | D06; static internals now audited in CODESIGNKIT.md; runtime correctness unverified |
| GSA password preparation                  | GSACryptoKit SHA256(password), optional hex digest for s2k_fo, PBKDF2-SHA256 | S16; parameters come from server                                                    |
| SRP proofs/session key                    | GSACryptoKit SRPClient start/processChallenge/verifyServerProof/sessionKey   | S16; protocol arithmetic delegated                                                  |
| GSA encrypted SPD/app tokens              | HMAC-SHA256 key/IV derivation, AES-CBC SPD, AES-GCM token data               | S16; GCM token splits 3-byte AAD, 16-byte nonce, trailing 16-byte tag               |
| ODA archive checksum                      | Direct Crypto SHA256 in AnisetteDataManager                                  | S24; mismatches are logged, not rejected                                            |
| ZIP checksums/compression                 | libdeflate CRC32/raw deflate, not signing cryptography                       | S11                                                                                 |

The CMS helper supplies imported intermediates if present, otherwise pinned built-in Apple WWDR G3/root certificates.
SideSign's leaf/key extraction and re-export lose imported intermediates, so the default app-signing roundtrip normally
relies on that fallback chain construction. Embedding certificates in CMS is not validating their trust or revocation.
No Apple network lookup is performed by AppBundleSigner for chain repair. [S05] [S06] [D08] [D09]

## 17. Archive/compression implementation and limits

The ZIP container implementation is SideSign Swift code; libdeflate provides CRC32 and raw DEFLATE buffers, not a
general archive library. Reader searches the final 65558 bytes for ZIP32 EOCD, reads UInt16 entry count and UInt32
catalog sizes/offsets, then parses central-directory entries. Entry reads seek local headers, use name/extra lengths,
and read the entire compressed payload. Methods 0 (store) and 8 (deflate) are supported. A deflated entry allocates the
entire declared uncompressed size and checks libdeflate status/output length. CRC is checked only if the declared CRC
is nonzero. Unsupported methods become corruptArchive. [S11]

Malformed catalog loops can break and return entries accumulated so far; the parser does not require the number parsed
to equal the declared count. ZIP64, encrypted ZIP support and multipart handling were not found. No encrypted-flag
handling or declared total expansion/entry-count/ratio policy is applied by the façade.
The README's streaming/exact-metadata language is broader than this implementation.

Writer reads entire source files, computes CRC32, optionally creates compressor/output buffers when level > 0 and keeps
deflate only if smaller than input. Failure to allocate/compress can fall back to stored data. It emits UTF-8 local
headers, holds central records in memory, then emits the directory/EOCD on close. Int16 levels are forwarded to
libdeflate without an application range check. UInt32 sizes/offsets and UInt16 entry/name counts impose ZIP32 limits;
checked Swift conversions can trap on oversized values rather than throw the documented Archive.Error. This consequence
is inferred from conversions, not exercised with oversized data. [S11]

| Aspect                                   | Verified handling / unresolved guarantee                                                                                         |
|------------------------------------------|----------------------------------------------------------------------------------------------------------------------------------|
| Permissions                              | Low nine POSIX permission bits, defaults 0644 files/0755 dirs; executable marked 0755 by delegated signer                        |
| Symlinks                                 | No symlink recreation or symlink-specific writer record; extraction treats payload as a file, packaging resolves canonical paths |
| Path preservation                        | Packager uses canonical relative paths; outside-root resolved entries are skipped, so alias layout is not faithfully preserved   |
| Timestamps                               | Writer addFile records source modification date in DOS form; extraction does not restore it; writeFile uses current time         |
| Owners/xattrs/ACLs/extra fields/comments | Not preserved by the inspected writer                                                                                            |
| Destination containment                  | unzipArchive appends the catalog name directly; no normalized-path containment or pre-existing symlink containment guard found   |
| Large input                              | Per-entry buffers plus catalog; compression can allocate input and output concurrently; no bounded-memory guarantee              |
| Finalization                             | zipDirectory explicitly throws close errors; zipAppBundle relies on Writer.deinit with try? close                                |

An archive entry can contain traversal components; absence of a containment check is verified. Exact URL normalization,
filesystem/sandbox consequences and exploitability require fixtures, so this is documented as an input-trust risk rather
than a demonstrated device exploit. No hostile archive was executed.

## 18. Temporary storage, cleanup and concurrency

| Scope                       | Ownership and lifecycle                                                                                                                |
|-----------------------------|----------------------------------------------------------------------------------------------------------------------------------------|
| signApp                     | Caller directory mutated in place; mobileprovision direct writes and dependency per-file replacements; no automatic backup or rollback |
| unzipArchive/unzipAppBundle | Caller destination; partial extraction survives failure; Payload removal happens after selected app move                               |
| zipAppBundle                | Fixed sibling app-name.ipa, deletes previous file; partial/archive-finalization outcome belongs to caller                              |
| Reader/Writer               | FileHandle held by mutable reference object, released at deinit; Writer close failures suppressed in deinit                            |
| ODA download                | UUID-named temporary ZIP removed with defer; extracted provider-library directory persists                                             |
| CLI signing                 | UUID workdir/defer cleanup for IPA extraction; direct .app input is modified in place even if an output copy is later requested        |
| SideStore                   | Context unique temporary directory, staged app/cache paths and explicit cleanup pipeline steps; not a cross-system rollback            |

Sources: [S02] [S11] [S12] [S24] [S36] [T05] [T19].

No public disk-capacity preflight or quota exists in the SideSign signer/archive helpers. Foundation write errors can
propagate; concurrent jobs targeting the same app or sibling output can collide. The Sendable signer value does not
serialize access to files. Reader/Writer share cursor/handle state and are not declared thread-safe.
AnisetteDataManager has unchecked-Sendable mutable provider/cache/mode/isCaching state; polling an isCaching flag is not
a demonstrated synchronization guarantee. The remote WebSocket session registry does use an NSLock. [S24] [S25]

A byStore job should own a unique staging/output namespace, serialize mutations within it and define cleanup after
success/failure/cancellation. That design is proposed, not supplied by SideSign.

## 19. Progress, async execution and cancellation

`signApp` is async in the protocol but its inspected local body calls synchronous filesystem/CodeSignKit work and has
no suspension/cancellation checks. The CodeSigner progress closure increments the supplied Foundation Progress by one
after a target; it never sets totalUnitCount or a complete stage plan. ResolveTarget-skipped items can still count as
targets because progress is called by the outer loops. [S02] [D05]

SideStore passes `progress:nil` and reports operation milestones 5 → 40 → 100 around preparation/signing.
It therefore does not display granular SideSign signing progress. Archive extraction optionally adds extracted byte
sizes, without an internally computed total. Network operations await URLSession; cancellation behavior there must not
be generalized to synchronous signing/archive loops. The non-Darwin continuation wrapper does not explicitly wire
Swift Task cancellation to its URLSessionDataTask. [S12] [S14] [T02]

The compatibility completion adapters spawn Tasks without returning handles. No local-signing cancellation token,
abort hook, cancellation-aware cleanup or rollback API was found. A byStore wrapper cannot promise instantaneous safe
mid-sign cancellation merely by cancelling its awaiting Task; it needs explicit job states and a safe discard boundary.

## 20. Error propagation matrix

Recovery entries below describe the actual caller boundary or a proposed safe retry scope; they are not hidden automatic
recovery in SideSign. Re-throwing preserves heterogeneous dependency/Foundation
errors. [S02] [S06] [S11] [S15] [S16] [S17] [S18] [S33]

| Stage/failure                           | Detection/error                                                          | Propagation and recovery boundary                                            |
|-----------------------------------------|--------------------------------------------------------------------------|------------------------------------------------------------------------------|
| Invalid app/plist/ID                    | AppBundle nil → SignerError.invalidApp                                   | signApp throws; caller discards stage                                        |
| Missing executable                      | No explicit SideSign guard; dependency resolveTarget can return nil      | No universal missing-executable error guarantee; fixture needed              |
| Missing profiles                        | Empty/no fallback profile → missingProvisioningProfile                   | Throws before that bundle's profile write; prior mutations may exist         |
| Wrong/nonmatching supplied profile      | Exact-or-first lookup; no strict mismatch rejection                      | Caller policy must reject incompatibility                                    |
| Bad keychain group                      | No dot → invalidApp; wrong array type only logs/keeps profile value      | Serialize failure or invalidApp throws                                       |
| Entitlement mismatch beyond this filter | No general equality/authorization validator                              | Can survive until external verification/device acceptance                    |
| Bad certificate bytes                   | X509 parsing nil → invalidData                                           | KeyStore import throws                                                       |
| Bad P12/password                        | Dependency parser error → pkcs12ImportFailed → KeyStore decryptionFailed | Wrong password and malformed contents not reliably distinguished             |
| Missing key                             | Direct KeyStore can contain empty Data; parser/CMS requires RSA key      | Later dependency certificate error; no constructor matching guard            |
| CSR or issuance failure                 | CSRBuilder throws; quota/CSR result codes mapped                         | No automatic revocation; SideStore asks user/handles retry/skip/cancel       |
| Expired/revoked cert/profile            | No signApp guard                                                         | SideStore validation/Apple/device services must establish status             |
| Unsupported/corrupt Mach-O              | CodeSignerError invalidMachO/signingFailed or target skipped             | Escapes if thrown; no automatic repair                                       |
| Nested signing failure                  | First throwing target aborts remaining loop                              | Previously signed targets remain changed                                     |
| Invalid/corrupt ZIP                     | file/read/local magic/method/length/CRC errors → Archive.Error           | Partial files persist; malformed catalog may yield partial parse             |
| Path traversal/ZIP bomb                 | No app containment/expansion policy found                                | Must enforce at future import boundary                                       |
| Insufficient disk/write failure         | Foundation/Archive write errors                                          | No disk preflight; partial output may remain                                 |
| Repackaging finalization failure        | Writer.close throwing, but zipAppBundle deinit suppresses it             | ZIP reopen/validation required to establish completed output                 |
| Post-sign validation failure            | No post-sign verifier called                                             | Not detected by this signing façade                                          |
| Network/portal decode error             | URLSession, ServerError with result/raw body                             | SideStore wrapper/operation surfaces; generic automatic retries not implied  |
| 2FA/repaired account                    | Typed handler request/retry or DeveloperPortalError                      | User callback owns choice/code; no handler → requiresTwoFactorAuthentication |
| ODA hash mismatch                       | Debug log only; extraction continues                                     | No integrity rejection at this layer                                         |
| Cancellation                            | No sign/archive checks                                                   | Awaiting Task cancellation alone does not undo writes                        |

## 21. Security and assurance boundaries

### Verified protections

- GSA verifies the SRP server proof before decrypting the SPD payload; AES-GCM token decryption authenticates its tag.
- Archive parsing checks several header/read bounds and deflate output size, plus nonzero declared CRCs.
- Selected authorization/cookie/token HTTP headers are masked for logging.
- ODA temporary ZIP cleanup uses defer; many delegated binary writes are atomic at the individual-file level.
- Remote provisioning WebSocket registry retrieval/removal is locked; endProvision closes its task with defer.

### Verified omissions and consequences needing follow-up

| Finding                                             | Source-established scope and implication                                                                                                    |
|-----------------------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------|
| Ineffective P12 export password                     | Builder writes unencrypted key bag; UI/storage names cannot be used as encryption evidence                                                  |
| No key/certificate correspondence check in SideSign | Association/parsing alone does not establish a usable identity                                                                              |
| XML profile parser without CMS trust validation     | Parsed fields do not authenticate the issuer or authorize a device                                                                          |
| Fallback profile and broad entitlement routing      | Main/extension/nested compatibility must be validated at a stronger boundary                                                                |
| No archive extraction containment/size policy       | Untrusted ZIPs must not be treated as safe because CRC/parser checks pass                                                                   |
| ODA SHA mismatch accepted                           | Metadata checksum is advisory at this pin; provider bytes need independent provenance/integrity policy                                      |
| Secret-bearing diagnostic output                    | Authentication verbose log directly interpolates idmsToken; trusted-device security-code header is not in the sanitizer's sensitive-key set |
| Raw error payloads                                  | ServerError descriptions/raw decode failures can carry service/session material; debugLog is always on                                      |
| Persistent app-bundle P12 copies                    | SideStore embedding creates distributable sensitive artifacts; export password path is ineffective                                          |
| No zeroization, rollback or whole-output verifier   | Caller must manage lifetime, private stage ownership and independent output acceptance                                                      |

Sources: [S02] [S06] [S11] [S12] [S13] [S16] [S24] [D09] [T20].

`sanitizeHeadersForLogging` masks authorization/proxy-authorization/session/GS/identity tokens and cookie headers,
preserving suffixes. It does not redact every anisette/device field or `security-code`.
`sanitizeTokens` masks selected decrypted app-token fields but does not cover direct log interpolation elsewhere.
Default verbose=false reduces exposure; it does not make always-on debug payload errors secret-safe. [S39] [S16]

**Unverified:** exploitability of malformed ZIP/ASN.1/Mach-O input, cryptographic implementation correctness, memory
safety in native dependencies and acceptance of produced signatures by current iOS. No vulnerability proof-of-concept,
credential flow or device test was executed. The table records specific implementation behavior and motivates bounded
future validation rather than alleging every input is exploitable.

## 22. Exactly how official SideStore uses SideSign

### 22.1 Integration inventory

This inventory follows calls and aliases, not just import statements. The authenticated proxy resolves team/session
from AuthManager and then calls the concrete shared ALTAppleAPI/DeveloperPortal. Its management methods are reached
from DeveloperServicesViewModel, so operations outside the minimal install path must not be marked unused. [T07] [T16]

| SideStore component                                        | SideSign APIs and purpose                                                                 | Inputs → outputs                                                                   | Error/result handling and evidence                                                                            |
|------------------------------------------------------------|-------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------|
| SignInOperation/AuthManager/DeveloperPortalProxyWithAuth   | authenticate, AuthSession, Account, Session                                               | User credentials + fresh anisette + Xcode/repair/2FA callbacks → account/session   | async throws; sign-in handler/UI owns prompts and errors; T07/T08, S15/S16                                    |
| Team selection                                             | fetchTeams, Team/TeamType                                                                 | Account + session → permitted team list                                            | noTeams/server errors; selected team persisted by caller; T07/T08                                             |
| DeviceRegistrationFlow                                     | fetchDevices/registerDevice, DeviceType                                                   | Live discovered device identity, team/session → registered device record           | App/device flow owns discovery and retries; SideSign does not obtain UDID; T09                                |
| CertificateProvisioningFlow                                | fetchCertificates/addCertificate/revokeCertificate                                        | Team/session and machine name → public certs or key-bearing KeyStore               | Existing-key reuse, revocation decision and retry/skip/cancel remain in SideStore; T09                        |
| CertificateManager/CertificateStore                        | KeyStore P12 init/export, X509 metadata, compatibility methods                            | Imported/stored P12 and password → active/cached identity or export bytes          | Keychain ownership and password selection external; export password limitation applies; T06                   |
| Certificate import/export UI                               | X509Certificate(data:), KeyStore, encryptedP12Data/privateKey/data                        | User files/password/key → imported model/share file                                | Advanced conditional feature, UI catches/shows errors; T17                                                    |
| VerifyCertificateOperation/CodeSignValidator/OCSPValidator | Certificate/profile metadata and profile.certificates                                     | Running/target identity/portal list → local validation state                       | Separate app policy, OCSP errors can be treated permissively; no general SideSign verifier; T10               |
| FetchProvisioningProfilesOperation                         | AppBundle entitlements, Feature/Entitlement tables, AppID/group APIs and profile download | Main/appex identifiers, custom/additional entitlements, team → profile dictionary  | Coalesces requests, handles quota, group choices, then throws failures; T03                                   |
| DeveloperServicesViewModel                                 | Full registered-device/AppID/group/profile/cert management proxy                          | User management selections → portal mutation/results                               | UI task/catch paths; create/update/delete are conditional but used; T16                                       |
| SyncAppIDsOperation/App IDs UI                             | fetchAppIDs, AppID                                                                        | Authenticated team → cached/displayed App IDs                                      | Propagates async errors; T21                                                                                  |
| ProfileManager/profile UI                                  | ProvisioningProfile/ListedProvisioningProfile/ProfileType                                 | Imported or fetched raw profiles → metadata, selections/export                     | App owns local file operations and user decisions; T22                                                        |
| DownloadAppOperation                                       | unzipAppBundle(toDirectory:), ALTApplication                                              | IPA or prepared directory → parsed cached app                                      | Throws extraction/model error into operation result; T05                                                      |
| StageBackupAppOperation                                    | unzipAppBundle                                                                            | Bundled SideBackup IPA → helper stage                                              | Conditional backup/activation feature; same archive boundary; T05                                             |
| ResignAppOperation                                         | InfoPlistParser/AppBundle, ALTSigner initializer/signApp                                  | Prepared stage + team + KeyStore + array of profiles → same signed directory       | Milestone progress, nil SideSign progress; reparses ALTApplication and throws if nil; T02                     |
| CreateIpaOperation                                         | zipAppBundle(compressionLevel:.none)                                                      | Resigned bundle → IPA URL in context                                               | Only if preferResignedIPA or export enabled; throws except implicit close limitation; T04                     |
| SendAppOperation/InstallAppOperation                       | AppBundle/profile/cert models only                                                        | Signed IPA or tree → Minimuxer upload/install                                      | Device work is outside SideSign; installation/context errors surfaced; T14                                    |
| RefreshAppOperation                                        | Profile model .data only                                                                  | New profiles → Minimuxer installProvisioningProfiles                               | No signer/archive call; updates installed metadata after service loop; T14                                    |
| MyApps backup export/import                                | zipDirectory / unzipArchive                                                               | Backup directory ↔ ZIP                                                             | Optional user feature; not mandatory local signing; T23                                                       |
| Bundle/plist/Mach-O/resource UI                            | AppBundle/InfoPlistParser/Entitlement/X509 helpers                                        | App files → views/diagnostics/customization metadata                               | CodeSignKit is also imported directly in viewers; do not attribute its entire public surface to SideSign; T18 |
| AppDelegate/settings                                       | AltSign/SideSignLogging.setLogging                                                        | UserDefaults diagnostic choice → global verbose flag                               | Also controls AnisetteKit verbose; debug output stays on; T24                                                 |
| SideSignConfigManager                                      | SideSignHeaders + DeveloperPortal.customHeaders                                           | Library/sidesign-config.json → applied/persisted headers                           | JSON import/export/default reset; malformed load falls back to defaults; T12                                  |
| AnisetteProvider remote branch                             | AnisetteDataManager.shared.fetchAnisetteDataWithFailover                                  | Ordered server list, identifier, ADI blob, request headers → data/new blob         | Caller persists fresh ADI and successful URL; per-error UI callback, later failure still throws; T11          |
| OnDeviceAnisetteManager                                    | Explicit AnisetteDataManager; remoteODA mode                                              | App-group/fallback dirs, metadata/fallback URLs, identifier/ADI → headers/new blob | Actor wrapper, Keychain persistence owned by app; local generation can require library download; T11          |
| Keychain migration/certificate detection                   | KeyStore aliases/Data.isPKCS12                                                            | Legacy cert/key or stored bytes → migrated P12/selected parse path                 | Weak outer-SEQUENCE heuristic, not P12 validation; T15                                                        |

Most app source imports are uses of models, enum keys and error values rather than an additional signing entry.
The only normal app `ALTSigner(...)` call found is the private resign helper. No app use of the SideSignCLI executable,
dynamic product, fetchAuthDevices/removeAuthDevice or raw sendAuthenticationRequest was identified after tracing the
proxy/aliases. Core signing's lower-level dependency APIs remain indirectly used even if absent from app text searches.

### 22.2 User action → signed artifact → device handoff

`AppViewController.downloadApp()` calls `AppManager.shared.install(.app(self.app), ...)`; My Apps IPA import calls
`install(.url(url), ...)`. `AppManager.install` resolves the target, handler and database context, then calls
`PipelineRunner.performSingleOperation(.install(app), ...)`, which owns a detached Task and maps the group result to
the completion callback. The declared step list is the authoritative order; authentication/readiness happen through
the outer pipeline and its managers. [T01] [T19] [T23] [T25]

```mermaid
sequenceDiagram
    participant U as SideStore user and AppManager
    participant P as Pipeline operations
    participant A as AuthManager and portal proxy
    participant S as SideSign
    participant D as CodeSignKit
    participant M as Minimuxer device services
    U ->> P: Install or full resign request
    P ->> S: unzipAppBundle and parse AppBundle
    P ->> P: Verify source IPA, stage and customize
    P ->> A: Resolve identity and validate certificate
    A ->> S: Auth, certificate and portal APIs as needed
    S -->> A: Session, identity and portal models
    P ->> A: Register IDs/groups and request profiles
    A ->> S: downloadProvisioningProfile
    S -->> A: Profile data
    A -->> P: Profiles by main and extension ID
    P ->> P: Rewrite staged plists and remove stale signature dirs
    P ->> S: ALTSigner.signApp with nil progress
    S ->> D: Sign mutable tree using prepared XML
    D -->> S: Return or throw
    S -->> P: Return or propagated error
    opt IPA preferred or export enabled
        P ->> S: zipAppBundle with no compression
        S -->> P: IPA URL
    end
    P ->> M: Upload IPA or app tree and install
    M -->> P: Device result
    P -->> U: Persisted result or operation error
```

The exact install steps around this boundary are download → verify → cache → stage → user customization → update
certificate → verify certificate → icon/extension choices → fetch profiles → extension-ID preparation → embed signing
certificate → resign → create IPA → optional export → send → install → certificate/metadata cache → cleanup.
The full-resign variant stages existing cached data and patches stored customizations before analogous signing steps.
SideSign does not orchestrate those UI/database/device transitions. [T01]

After signApp returns, SideStore constructs ALTApplication from the output URL; this establishes model parseability,
not CMS/CodeResources/signature verification. A successful upload or install is a further, separate outcome.
SideSign errors propagate through ResignAppOperation and PipelineExecutor/Runner to the operation/group result and UI;
they are not universally converted into a single SignerError or automatically repaired. [T02] [T19]

### 22.3 Profile-only refresh

My Apps calls `AppManager.refresh`; it creates/reuses a RefreshGroup and runs
`pipelineRunner.perform(installedApps.map { .refresh($0) }, ...)` in a detached Task. The refresh definition is
updateAppCertificate → verifyCertificate → fetchProvisioningProfiles → cacheResignedMetadata
→ refreshApp. RefreshAppOperation invokes Minimuxer profile installation using each profile's raw bytes and then updates
database expiration/profile state. It neither repackages nor uploads an app nor invokes AppBundleSigner.
Failure after one profile is installed is not an atomic rollback across profiles. [T01] [T14]

This matters for a minimal byStore design: renewing Apple authorization and replacing profiles should be a separate
operation from generating code signatures and reinstalling an IPA. A later need for a full resign is a different branch,
not an assumption about every refresh.

### 22.4 Usage classification

| Capability                                                             | Classification in official SideStore                                            | Scope of evidence                           |
|------------------------------------------------------------------------|---------------------------------------------------------------------------------|---------------------------------------------|
| AppBundleSigner/ALTSigner                                              | Directly used on install/full resign/SideBackup paths                           | T01/T02                                     |
| CodeSignKit Mach-O/CMS/resources                                       | Indirectly used by AppBundleSigner                                              | S02/D05–D08                                 |
| P12 import/export and certificate parsing                              | Direct/indirect core identity management; export UI conditional                 | T06/T17                                     |
| CSR generation                                                         | Indirect through portal addCertificate                                          | S17/T09                                     |
| Auth, teams, device registration, App IDs/groups/team profile download | Direct through authenticated proxy, with conditional network acquisition/reuse  | T03/T07–T09                                 |
| Manual profile CRUD and registered-device management                   | Conditionally used advanced app features                                        | T16                                         |
| Archive app extraction and uncompressed IPA packaging                  | Direct; packaging can be skipped for directory transfer                         | T04/T05/T14                                 |
| General ZIP backup import/export                                       | Conditional backup feature                                                      | T23                                         |
| Anisette V3/V1, local/remote ODA acquisition                           | Conditional according to provider mode and cache                                | T11/S24/S25                                 |
| Typed auth DTOs                                                        | Publicly available; actual auth uses dictionaries, no app construction found    | S16/S31; constructor search                 |
| Trusted Apple-account device list/removal                              | Available but no app call/proxy found; CLI does use it                          | S22/S36 and app-wide symbol search          |
| Dynamic product, CLI persistence/interactive commands                  | Available package products, unused by iOS app integration                       | S01, Xcode local package/product references |
| Raw/ad-hoc signing and verifier from CodeSignKit                       | Not exposed by AppBundleSigner; CLI/dependency APIs cannot be assumed app usage | S02/S36, consumer search                    |
| Complete arbitrary Watch/nested provisioning                           | Unverified, not a capability established by recursive code discovery            | S02/S03/D05                                 |
| Encrypted P12 export                                                   | API requested/used, but encryption not implemented by pinned export path        | S04–S06/D09/T17                             |

“Available but no app call found” is scoped to the complete official app/Shared/helper/widget tree at the recorded
commit,
after aliases and the proxy were followed. It is not a claim that no other SideSign consumer uses that API.

### 22.5 Responsibility matrix for byStore boundaries

| Operation                    | SideStore owns                                                   | SideSign owns                                                 | Other dependency/authority                      |
|------------------------------|------------------------------------------------------------------|---------------------------------------------------------------|-------------------------------------------------|
| Authentication               | User prompts, credential/token retention, session renewal policy | GSA requests, proof/token processing, callbacks               | GSACryptoKit primitives, Apple account service  |
| Certificate creation         | Select/reuse/revoke decision and persistence                     | Generate request, submit CSR, associate returned cert/key     | CodeSignKit RSA/CSR; Apple issuer               |
| Private-key storage          | Keychain, cached identity, export/embed decisions                | In-memory KeyStore and conversion façade                      | Platform Keychain via app wrapper               |
| Provisioning generation      | Final IDs/features/groups/device/team policy                     | Developer-service requests and response parsing               | Apple grants/returns profile                    |
| IPA acquisition/modification | Network source trust, staging, IDs/plist/extension choices       | ZIP/model/plist helpers when invoked                          | Foundation filesystem; libdeflate               |
| Entitlements                 | Requested feature/group policy and custom context                | Profile-key filter/keychain-prefix transformation/XML routing | CodeSignKit embeds XML/DER into signatures      |
| Code signing                 | Invoke/check job and handle failure                              | Coordinate app/direct extension preparation                   | CodeSignKit binary/CMS/resource algorithms      |
| IPA packaging                | Decide when/where and hand off result                            | Swift ZIP façade/engine                                       | libdeflate compression/checksum                 |
| Installation                 | Readiness, pairing/VPN, upload, install, persistence             | No device-service installer                                   | Minimuxer/device services                       |
| Refresh                      | Profile-only pipeline and database update                        | Fresh authorization/profile request/parsing                   | Apple profile issuance + Minimuxer installation |

### 22.6 Authentication, portal transport and anisette execution

The auth implementation uses request dictionaries, not the public typed request DTOs. Its exact main path is: [S16]

1. Trim/lowercase the Apple ID; construct anisette/client fields and an SRPClient; generate public A.
2. POST GSA init with A2k/cpd, protocols s2k and s2k_fo, and username. Require challenge, salt, iteration count and
   server B.
3. SHA256 the password; for s2k_fo use UTF-8 hex digest, otherwise raw digest; PBKDF2-SHA256 with server parameters.
4. SRP processChallenge returns M1; POST complete, require encrypted SPD and M2, verify M2 before using session key.
5. Derive SPD key/IV through HMAC-SHA256 labels and decrypt AES-CBC; parse plist/JSON, require DSID and IDMS token.
6. Interpret trusted-device/SMS/voice/secondary/pushed-code modes; invoke the handler state machine. No handler throws.
   Delivery choices request a code; entering one before a channel is selected throws. Incorrect codes become a retry
   prompt, rate limits throw, cancel throws userCancelled. Phone success also requires the PE-token response header.
7. After successful 2FA, recursively authenticate again. TaskLocal state prevents endlessly repeating the pushed-code
   branch after it was handled; this is not a universal retry/deadline limit for every auth mode.
8. On account repair, choose provided/fallback URL/message and await the caller's decision. Default handler proceeds;
   cancellation throws accountRepairRequired rather than performing account repair itself.
9. Require sk/c in decrypted data, compute app-token checksum HMAC over apptokens/DSID/configured app and request
   tokens.
10. Decrypt token payload with AES-GCM, find t/app/token, parse expiry/ttl variants, construct Session and fetch
    Account.
    Session creation is not secure persistence; SideStore stores credentials/token/ADI and later reconstructs sessions.

The trusted-device callback model is asynchronous but displays no UI itself. SideStore SignInOperation and its handler
own dialogs/code entry; no credentials or verification codes were supplied during this audit. Session.isValid returns
true if expiration is absent, so it cannot be used as a remote authentication-health test. [S15] [S16] [T07] [T08]

**Portal transport:** sendRequest XML-serializes clientId/protocolVersion/random requestId plus optional team and action
parameters, POSTs to the action URL with clientId query and session/anisette headers, checks decoded result errors, then
tries plist followed by JSON model decoding. sendServicesRequest wraps urlEncodedQueryParams in a JSON POST and sends
the original GET/DELETE verb in X-HTTP-Method-Override. It can omit anisette only when requested. Both parse body-level
errors; neither supplies a universal retry policy or unconditional non-2xx rejection for every body shape.
Empty responses have special EmptyResponse/204/delete branches. Decode failures preserve raw payloads in errors. [S15]

**Anisette orchestration:** SideStore selects on-device via its actor-backed manager or remote via AnisetteProvider.
The SideSign manager chooses explicit mode or activeMode; absent mode fails. LocalODA uses supplied library/provisioning
paths, remoteODA loads/downloads libraries then returns a local provider, remote uses the RemoteAnisetteDataProvider.
All return headers through AnisetteKit and require eleven nonempty values before forming AnisetteData. This validation
checks fields, not whether Apple accepts them. [S24] [S25] [T11]

Remote results cache for 30 seconds by server URL and identifier UUID. Headers and existing ADI blob are not additional
cache-key inputs. On failure a relevant cache is cleared. The onError callback is awaited but even a true result still
ends by throwing the original error; it does not turn failure into success. Failover catches failures and makes one
cyclic pass through the supplied server list, including handler-thrown errors in that catch path. There is no explicit
cancellation/error classification that guarantees every user-decline immediately stops failover. onSuccess records the
successful server; SideStore persists returned ADI bytes and active server choice. [S24] [T11]

Remote provider getAnisetteHeaders tries /v3/get_headers with identifier and Base64 ADI when ADI exists, then can fall
back to root GET. Provisioning uses a WebSocket: GiveIdentifier → send identifier; GiveStartProvisioningData → send
spim;
GiveEndProvisioningData → return cpim and store socket under a numeric session; endProvision retrieves/removes that
socket, sends ptm/tk, requires nonempty Base64 adi_pb in ProvisioningSuccess and closes it. Failed start closes the
socket;
a successfully started but never-ended session has no public SideSign cancellation hook. [S25]

ODA metadata accepts direct URL/Base64 metadata, server-list oda object/path or fallback URL. It can write/download a
temporary ZIP, extract into a persistent library directory, check required library presence and cache an AnisetteClient.
Existing library presence can skip downloads; optional SHA mismatch only logs. The native libraries' contents and
Apple/provider-side provisioning algorithms are delegated or unavailable and are not reconstructed in this SideSign
audit.

## 23. Dependencies and integration contracts

The root package has **five direct remote dependencies**. Exact revisions below come from its own lockfile and match the
available source checkouts. Branch names are declarations, not a substitute for these SHAs. No dependency was updated.
The broader [REF.md inventory](../REF.md#3-dependency-inventory-and-count-rules) remains authoritative for the
ecosystem.

| Direct package / repository                                     | Pin and local source                                                                | APIs/function used                                                                                | Required for observed use / license status                                                                       |
|-----------------------------------------------------------------|-------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------|
| [CodeSignKit](https://github.com/mahee96/CodeSignKit)           | `d0c67710fda9a2646b9e829cb2cf443892728371` (main); ref/sources/CodeSignKit          | CodeSigner, MachOParser, X509Certificate, ASN1Helper, CSRSubject/CSRBuilder, PKCS12Parser/Builder | Mandatory for current local signer/identity adapters; AGPL-3.0 text present, grant/notices review still required |
| [GSACryptoKit](https://github.com/mahee96/GSACryptoKit)         | `eae2590eaf17fe98ce9c76b3ec2bd42b780eb123` (main); ref/sources/GSACryptoKit         | SRPClient and CryptoUtilities SHA/PBKDF2/HMAC/AES                                                 | Required for current GSA auth, not invoked by local signApp; AGPL-3.0 text present                               |
| [AnisetteKit](https://github.com/mahee96/AnisetteKit)           | `db8b41022697b6c19be8a5f01a1ce834145a2a26` (main); ref/sources/AnisetteKit          | AnisetteClient, AnisetteDataProvider/Response, headers/DTO/constants/logging                      | Current auth/provider graph; local ODA conditional, remote provider uses same contracts; AGPL-3.0 text present   |
| [SideStore/libdeflate](https://github.com/SideStore/libdeflate) | `da6c7dae03b78dc71af973664575e4209786fbfe` (master); ref/sources/libdeflate         | alloc/free compressor/decompressor, raw deflate bound/compress/decompress and CRC32               | Archive path; C GNU11; COPYING has MIT-style permission text, full notices remain dependency audit work          |
| [apple/swift-crypto](https://github.com/apple/swift-crypto)     | exact `4.3.1`, `bb4ba815dab96d4edc1e0b86d7b9acf9ff973a84`; ref/sources/swift-crypto | Direct Crypto SHA256 for ODA; Crypto/CryptoExtras in signing/auth dependencies                    | Crypto graph; Apache-2.0 root text, bundled notices/exception qualification not fully audited here               |

Important transitive boundaries:

- **swift-asn1 1.6.0**,
  `9f542610331815e29cc3821d3b6f488db8715517`, [apple/swift-asn1](https://github.com/apple/swift-asn1),
  source in ref/sources/swift-asn1: CodeSignKit declares it; ASN.1/crypto integration, Apache-2.0 root text.
- **Unicorn 2.1.4-xcf-a53ddc9**, source `a53ddc9ac6d65b24936d4a37917333fcd816cfd0`:
  AnisetteKit's Darwin binary target; source in ref/sources/unicorn. SwiftPM checksum
  `52e4ac9e2d704c4941adc2c381df8706aabf673dc843611a90b33ad349d562db`.
  Non-Darwin native target links a system unicorn library. Archive-to-source build provenance/license composition
  remains unverified.
- **AnisetteKit anisette_core** is a C++17 native target, not a separate SideSign target. Provider library bytes
  downloaded
  at runtime are not established by its source checkout or the Unicorn checksum.
- **OpenSSL 3.6.2000** is a Darwin test dependency of the inspected CodeSignKit and GSACryptoKit manifests.
  It is not a linked SideSign app runtime dependency through those target edges. RemotePairingKit's OpenSSL runtime edge
  belongs to Minimuxer and must not be confused with this graph.
- **swift-crypto native backend:** CryptoExtras declares CCryptoBoringSSL/shims; platform/manifest conditions select
  backend edges. Source is present in the checkout; complete bundled notices/native correctness are not audited here.

```mermaid
flowchart TD
    SS["SideSign library"] --> CS["CodeSignKit pinned source"]
    SS --> GS["GSACryptoKit pinned source"]
    SS --> AK["AnisetteKit pinned source"]
    SS --> LD["SideStore libdeflate C"]
    SS --> SC["swift-crypto 4.3.1"]
    CS --> SC
    CS --> ASN["swift-asn1 1.6.0"]
    GS --> SC
    AK --> Native["anisette_core C++17"]
    Native --> Unicorn["Darwin Unicorn binary or system library"]
    SS -.-> ODA["External ODA library bytes"]
    AK -.-> ODA
    Tests["CodeSignKit and GSA tests"] -.-> SSL["Darwin test-only OpenSSL binary"]
```

All named package/source references are available locally. Missing assurance concerns separately released binary
archive provenance, actual runtime ODA library bytes and complete licensing/correctness review, rather than missing
SideSign or dependency Git repositories. No binary archive or provider library was downloaded in this task.

### Dependency audits and remaining assurance boundaries

| Dependency              | Questions that this audit must not pretend to close                                                                                                                                                                                                                                           |
|-------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| CodeSignKit             | [Static audit complete](CODESIGNKIT.md); P12 MAC/algorithm/key correspondence, special-slot/trust verification, Mach-O bounds/header slack/FAT64, DER/requirements constants and resource safety findings now documented. Fixes, negative cases and independent/device validation remain open |
| GSACryptoKit            | SRP groups/proofs, KDF parameters, AES/GCM/CBC implementation/error handling, secret lifetime and platform backend                                                                                                                                                                            |
| AnisetteKit/Unicorn     | [Static provider, persistence, cancellation, native memory/threading and trust audit](ANISSETTEKIT.md); exact binary/source correspondence, current platform builds and runtime behavior remain open                                                                                                                                 |
| libdeflate              | Native buffer contracts/platform builds; SideSign must separately fix its ZIP container policy/limits                                                                                                                                                                                         |
| swift-crypto/swift-asn1 | Exact used APIs/backends, bundled notices, updates and malformed-data contracts                                                                                                                                                                                                               |

### License and attribution inventory

SideSign's README declares GPL-3.0 and credits mahee96/Magesh K, Riley Testut/AltSign, PyDunk, GSACryptoKit,
CodeSignKit,
AnisetteKit and Unicorn. The pinned tracked tree has no standalone LICENSE file. Source headers include SideSign and
SideStore copyrights, while the consuming app retains upstream authorship. Declared GPL text/name is not a complete
grant/notice audit, and package wrapping or an independent byStore repository does not resolve reuse obligations.
Dependency license headers above were read only to identify their declared text; complete license compatibility and
distribution decisions remain unresolved. [S38] [D01] [D02] [D03] [D04] [D11]

## 24. Advanced configuration inventory

SideSign itself has no UserDefaults UI or signing-settings object. Most knobs are constructor/method arguments,
public header values, compile-time constants or caller policy. [S02] [S15] [S24] [S26] [S27]

| Setting/default                                                      | Effect and input                                                                                                                         | Class / SideStore use / byStore exposure                                                                              |
|----------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------|
| app URL, team, keyStore, profile array / no defaults                 | Defines mutable signing job; wrong values can damage stage or produce unauthorized output                                                | Required configuration; automate validated construction, not free-form normal UI                                      |
| profile matching / exact then first                                  | Fallback policy internal to signer; array order matters when no match                                                                    | Internal detail to replace/guard with strict planned mapping                                                          |
| progress / nil                                                       | Target-count increments only                                                                                                             | Internal integration; map to honest job progress, no arbitrary percentage promise                                     |
| CodeSignKit options/teamID/password                                  | Not exposed by AppBundleSigner; dependency defaults are empty options, nil teamID and empty password                                     | Internal, not a SideSign advanced mode to expose                                                                      |
| KeyStore import password / nil→empty                                 | P12 decoding only; stored property is not automatically export password                                                                  | Required secret input when importing; user supplies securely                                                          |
| export password / nil                                                | Forwarded but ineffective builder argument                                                                                               | Do not expose as secure encryption feature at this pin                                                                |
| SideSignHeaders defaults                                             | Constants for GSA service/headerVersion/authApp/userAgent, AppleAuth appIDKey/userAgent and developer client/protocol versions/userAgent | Automatically manageable protocol config; app advanced JSON editor exists, byStore can keep a diagnostic escape hatch |
| URLSession / shared                                                  | DeveloperPortal injection seam, request/cookie/transport behavior                                                                        | Internal/test seam, not routine user setting                                                                          |
| verificationHandler / nil                                            | Nil causes 2FA-required error; response chooses trusted-device/SMS/voice/code/cancel                                                     | Required user interaction when requested; no automatic code entry                                                     |
| accountRepairHandler / default proceed                               | Default acknowledges repair prompt and continues token flow; custom caller can cancel                                                    | Required user decision boundary; SideStore supplies handler                                                           |
| machinePassword / nil                                                | Stored in resulting Session, not used to encrypt local signing output                                                                    | Internal session data; do not present as P12 password policy                                                          |
| CertificateType / development helper default                         | Selects endpoint category and free/paid validation                                                                                       | Automatic normal development choice; advanced paid management optional                                                |
| isTeamProfile / true                                                 | Generate/download current team profile; false finds persisted manual profile                                                             | Automatic default; manual profile management advanced                                                                 |
| profile type/subPlatform/distributionType / limited or mapped helper | Changes portal issuance request, not bundle identity automatically                                                                       | Advanced policy; preserve if product needs multiple distribution modes                                                |
| compression / none IPA, standard directory                           | Stored vs raw deflate; memory/time tradeoff                                                                                              | Automatically choose; arbitrary raw level not needed in primary UI                                                    |
| Anisette mode / initially nil                                        | remote, localODA, remoteODA; no mode → modeNotConfigured                                                                                 | Required auth configuration; app defaults on-device via remoteODA setup                                               |
| baseDirectory / platform-specific fallback                           | iOS app support, tvOS caches, otherwise environment/home path; local/remote libs and provisioning subdirs                                | Internal storage; SideStore uses app-group/fallback actor wrapper                                                     |
| identifier/ADI blob/headers                                          | Provider identity and persistent trust state supplied by caller                                                                          | Automatically retained with deliberate manual reset/import controls                                                   |
| remote cache / 30 seconds                                            | Cache keys server URL and UUID, not all headers/blob arguments                                                                           | Internal; invalidation needed on relevant configuration changes                                                       |
| failover startIndex / 0                                              | One rotated pass through list; invalid index resets to zero                                                                              | Auto-manage; explicit provider choice still user controlled                                                           |
| validateServer strict / false; timeout 3s                            | Non-strict accepts HTTP-success probe; strict expects recognizable fields                                                                | Diagnostic readiness only; not account health proof                                                                   |
| remote request timeout / 15s                                         | Remote provider HTTP calls                                                                                                               | Internal default; controlled diagnostics if needed                                                                    |
| setupFromRemote force / false                                        | Reuses existing libraries if present unless forced                                                                                       | Advanced cache repair; avoid deleting identity as generic recovery                                                    |
| ODA optional SHA                                                     | Compares but proceeds on mismatch                                                                                                        | Unsafe to describe as enforcement; byStore needs fail-closed integrity policy                                         |
| logging / verbose=false                                              | setLogging also affects AnisetteKit; debugLog still prints                                                                               | Diagnostic option with redaction required before sensitive flows                                                      |

Header literal values and URLs are version-specific implementation inputs in Constants/SideSignHeaders; they should not
be changed by blanket branding replacement. Retaining an advanced escape hatch is different from making arbitrary
protocol headers a primary installation step.

### 24.1 Literal protocol and provider defaults

These are pinned source constants, not account credentials or proof of current Apple service
requirements. [S26] [S27] [D03]

| Configuration field                                                                | Default                                                                                       |
|------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------|
| grandSlam.service / headerVersion / authApp                                        | `iCloud` / `1.0.1` / `com.apple.gs.xcode.auth`                                                |
| grandSlam.userAgent                                                                | `AuthKit/1 (Macintosh; OS X 26.6) (com.apple.dt.Xcode/26.0)`                                  |
| appleAuth.appIDKey                                                                 | `ba2ec180e6ca6e6c6a542255453b24d6e6e5b2be0cc48bc1b0d8ad64cfe0228f` (public protocol constant) |
| appleAuth.userAgent                                                                | `AuthKit/1 (Macintosh; OS X 26.6)`                                                            |
| developerServices.clientID / protocolVersion / servicesProtocolVersion / userAgent | `XABBG36SBA` / `QH65B2` / `v1` / `Xcode`                                                      |
| Inherited anisette clientInfo                                                      | `<MacBookPro18,3> <macOS;26.6;25F84> <com.apple.AuthKit/1 (com.apple.akd/1.0)>`               |
| Inherited anisette userAgent                                                       | `AuthKit/1 (Macintosh; OS X 26.6) (com.apple.akd/1.0)`                                        |
| Native provider library filenames                                                  | `libstoreservicescore.so` and `libCoreADI.so`                                                 |
| Manager directory components                                                       | `.sidesign`, `local-libs`, `remote-libs`, `provisioning`                                      |
| Cache-poll interval / remote cache / validation timeout / remote HTTP timeout      | `200 ms` / `30 s` / `3 s` / `15 s`                                                            |

Changing these fields can break authentication/provider interoperability. SideStore's advanced JSON settings allow such
changes, but byStore should manage a versioned known configuration and reserve manual overrides for explicit
diagnostics.

## 25. byStore architecture recommendations

**Recommendation (inferred from inspected boundaries):** place SideSign behind separate local-signing and Apple-service
interfaces, pin the current resolution and keep caller-owned staging/validation policy. Begin with the existing package
for behavioral comparison, but treat the specific security/correctness findings as acceptance gates before using
credentials or exporting artifacts. No integration has been implemented in this task.

| Approach                           | Evidence-based tradeoff                                                                                                                                                            |
|------------------------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| Reuse package directly everywhere  | Least adapter work, broad coupling to ALT/model names, mutable globals and combined native/auth graph; difficult to enforce stronger policy at every call                          |
| Dedicated capability adapters      | Recommended boundary: isolate identity/provisioning/auth/archive/signing, normalize errors, control storage and validation without duplicating crypto                              |
| Vendor selected source             | Can trim coupling or repair behavior but inherits maintenance/license/provenance obligations and requires review of the actual complete subset                                     |
| Reimplement selected orchestration | The small signer/profile/entitlement policy is understandable from this audit; replacement must preserve intended capability behavior while fixing fallbacks and validating output |
| Use CodeSignKit directly           | Removes SideSign orchestration only; still needs secure archives, identity/profile validation, entitlement policy, auth/portal/provider services and dependency assurance          |
| Other cryptographic/signing engine | No alternative was evaluated deeply enough here to claim equivalent iOS support or lower maintenance/security risk                                                                 |

Wrapping is an architectural boundary, not a cure for ineffective P12 encryption or missing checks inside a reused
implementation. Fixes/replacements need their own authorized implementation and validation task.

### 25.1 Conceptual signing module contract

Inputs should be immutable job descriptions, with a caller-owned isolated mutable stage and an explicit mapping for
every supported bundle. Keep identifiers and profile authorizations separate from UI names.

```text
SigningJob
  stageRoot                 caller-owned, exclusive writable tree
  expectedBundles[]         canonical relative paths and final identifiers
  identity                  leaf certificate + matching private key handle/material
  profilesByBundlePath      validated profile bytes and authorization metadata
  entitlementsByBundlePath  approved final values, with documented derivation
  outputPolicy              directory or finalized IPA; no input overwrite
  cancellation              job state; cancel before mutation or discard after return
  progressSink              typed stages + completed/total work where known

SigningResult
  outputLocation            explicit ownership/cleanup transfer
  artifactDigest            integrity of returned artifact
  signingReport             bundle/profile/key consistency and verifier findings
  warnings                  precise unsupported/unchecked conditions
  cleanupToken              stage disposal/retention policy

Failure
  input / identity / profile / entitlement / binary / archive / I/O /
  cancelled / verificationFailed / unsupportedStructure
```

This is a conceptual contract, not a Swift API file or a claim SideSign already accepts explicit final entitlements.
For its current API, an adapter must compare the derived output to the approved plan or change orchestration in a
separate implementation task. Do not pass an unchecked profile array and assume its order establishes authorization.

```mermaid
flowchart LR
    UI["byStore install or refresh intent"] --> Plan["Job planning and authorization policy"]
    Identity["Identity store"] --> Plan
    Portal["Apple service adapter"] --> Plan
    Input["Archive import and structure validator"] --> Plan
    Plan --> Stage["Exclusive staged app"]
    Stage --> Engine["Local signing adapter"]
    Engine --> Library["Pinned SideSign or reviewed replacement"]
    Library --> Verify["Independent output verification"]
    Verify --> Artifact["Owned signed artifact and report"]
    Artifact --> Device["Separate device installation adapter"]
    Plan -.-> Device
```

### 25.2 Smallest complete functional subset

| Capability                                                               | Classification for byStore                                                 | Reason                                                                                       |
|--------------------------------------------------------------------------|----------------------------------------------------------------------------|----------------------------------------------------------------------------------------------|
| App/bundle and per-extension structure inspection                        | Mandatory for install                                                      | Need every executable/bundle/profile and input identity accounted for                        |
| Usable certificate/private key, profile parsing + real validation        | Mandatory for install; identity continuity for later reinstall             | Portal cert alone cannot sign; constructors are insufficient checks                          |
| Mach-O/CMS and resource signing                                          | Mandatory for full install/resign; absent from normal profile-only refresh | Verified current execution contract                                                          |
| Safe IPA extraction; packaging or directory transfer                     | Mandatory import and at least one transfer format                          | IPA packaging conditional in SideStore, directory transport exists                           |
| Final identifier/entitlement/profile planning                            | Mandatory                                                                  | SideStore owns mutation; SideSign performs only a narrow profile filter                      |
| Auth/anisette/portal adapters                                            | Required for account-driven autonomous profile acquisition/renewal         | Local signer does not replace Apple authorization; can be separate from local signing module |
| Session/ADI/identity retention, renewal/error policy                     | Mandatory system capability for reliable repeat operations                 | Library returns values; app owns persistence                                                 |
| Profile-only service injection                                           | Mandatory for SideStore-equivalent refresh                                 | Belongs in device module, not signing module                                                 |
| P12 import                                                               | Conditionally required for imported/bootstrap identity format              | Replaceable representation; current SideSign signing internally roundtrips P12               |
| Encrypted identity export                                                | Optional user feature, currently blocked by pinned implementation          | Not necessary to sign locally; no verified encrypted builder                                 |
| ODA native provider                                                      | Conditional on chosen anisette mode                                        | Remote provider avoids local native library execution, while package coupling remains        |
| App Groups, extensions and their authorized entitlements                 | Required when supported apps use them                                      | Removing them globally would reduce functional equivalence                                   |
| User plist/icon/entitlement/profile overrides                            | Optional advanced product scope                                            | Not necessary to baseline install/refresh, must not bypass validation                        |
| Certificate revocation and manual portal CRUD                            | Optional management; issuance conflict resolution conditional              | Preserve explicit authorization and avoid automatic destructive actions                      |
| Backup/SideBackup/JIT/general ZIP backup/UI metadata                     | Optional beyond initial install/refresh baseline                           | Separate app features, not cryptographic prerequisites                                       |
| CLI products/storage, Windows compatibility, desktop inspection commands | Unnecessary for an iOS-only initial module                                 | Not linked/reached by SideStore iOS app                                                      |
| Trusted Apple-account device CRUD and unused auth DTO construction       | No demonstrated need in current iOS integration                            | Available library/CLI capabilities, not core install/refresh dependencies                    |
| Complete arbitrary Watch/macOS/system-extension signing                  | Unverified and outside a minimal promised structure set                    | Discovery suffixes do not establish provisioning/installation support                        |

“Unnecessary” applies to the proposed iOS install/refresh baseline, not to deleting upstream functionality or claiming
the package linker can safely strip all related code without a build/link audit. No code or dependency is removed here.

## 26. Runtime limitations and future validation checklist

Only static sources were inspected. No successful compile, real identity import/export, code-signing run, Apple
response,
physical-device installation, refresh or large-IPA benchmark is claimed.

The existing Swift Testing suite contains five tests: device initialization, CSR generation, portal singleton endpoints,
stored ZIP roundtrip and deflate ZIP roundtrip. There is no supplied complete signing/P12/profile/entitlement/security
acceptance suite in that file. Tests were read and not executed. [S35]

Future validation, to be authorized separately:

- [ ] Independently inspect exported P12 structure/encryption and verify wrong-password rejection before offering secure
  export.
- [ ] Verify imported key matches certificate and supported RSA/key container variants; preserve/check complete
  certificate chain.
- [ ] Reject invalid/forged/expired/wrong-device/wrong-team/wrong-certificate profiles before staging mutation.
- [ ] Require exact profiles for main and every supported extension; test wildcard and missing-profile cases.
- [ ] Assert final entitlement values for App Groups/keychain groups/get-task-allow and custom keys, including failed
  original-entitlement extraction.
- [ ] Exercise framework/dylib inside extension, same-basename extensions and nested Watch/app structures; validate
  callback mapping.
- [ ] Compare CodeDirectory/CMS/DER/CodeResources output against an independent verifier on thin/FAT ARM64 fixtures.
- [ ] Confirm unsupported/missing/encrypted executables and resource-read failures are surfaced, not treated as success.
- [ ] Validate ZIP traversal, absolute names, pre-existing symlink parents, malformed catalogs, zero CRC, ZIP64 and
  oversized/expansion-limit cases.
- [ ] Verify symlink/permissions/timestamp preservation requirements and fail clearly on unsupported archive layouts.
- [ ] Observe archive close/write/disk-full errors; reopen final IPA before handing it to device transfer.
- [ ] Measure peak memory and disk use for large apps and fat binaries on physical devices.
- [ ] Test same/different job path concurrency, cancellation, crash and abandoned-stage cleanup.
- [ ] Require ODA checksum rejection and provenance before executing acquired native library bytes.
- [ ] Test remote cache invalidation when headers/ADI/configuration changes; distinguish V1 compatibility and V3
  identity behavior.
- [ ] Exercise GSA s2k/s2k_fo, server-proof failure, SMS/voice/trusted-device retries, repair, rate limits and
  expired/missing TTL without logging secrets.
- [ ] Confirm SideStore-equivalent install and normal profile-only refresh separately on supported
  iOS/device/backend/VPN combinations.
- [ ] Verify extension/App Group/container continuity, self-update and retained signing identity across relaunch/update.
- [ ] Complete license/grant/notices and binary-source provenance review before redistribution.

These are proposed acceptance cases, not tests added to the application or executed by this task.

## 27. Source reference index

All source links are pinned to the revisions identified in the metadata/dependency table. Repository codes:
SS = SideSign; ST = official SideStore; CS = CodeSignKit; GS = GSACryptoKit; AK = AnisetteKit;
LD = SideStore/libdeflate; CR = swift-crypto; ASN = swift-asn1. Local roots are recorded in section 23.
The index covers all 44 SideSign library Swift source files, its manifests/scripts/tests/CLI and the relevant consumer
and dependency contracts. Paths and symbol tokens were checked in the pinned sources. This navigation check does not
replace inspected call chains or constitute a compiler/type-check proof.

| Evidence            | Repository-relative source                                                                                                                                                                                                                                                    | Important symbols                                                                                                                                                                  | Responsibility                                           | Sections          |
|---------------------|-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|----------------------------------------------------------|-------------------|
| <a id="s01"></a>S01 | SS: [Package.resolved](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Package.resolved)                                                                                                                                                  | `pins`                                                                                                                                                                             | Products, targets and lockfile                           | 3,23              |
| S01                 | SS: [Package.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Package.swift)                                                                                                                                                        | `SideSign`, `swiftLanguageModes`                                                                                                                                                   | Products, targets and lockfile                           | 1–4,23            |
| <a id="s02"></a>S02 | SS: [Sources/CodeSigning/CodeSignerAPI.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/CodeSigning/CodeSignerAPI.swift)                                                                                                    | `CodeSignerAPI`, `AppBundleSigner`, `signApp`, `SigningTargetType`                                                                                                                 | App/profile preparation and delegated signing            | 1,4–6,11–14,18–21 |
| <a id="s03"></a>S03 | SS: [Sources/Models/AppBundle.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/AppBundle.swift)                                                                                                                      | `AppBundle`, `loadExtensions`, `loadEntitlementsString`, `allAppBundles`                                                                                                           | Bundle metadata/extensions/executable inspection         | 2,4–7,11          |
| <a id="s04"></a>S04 | SS: [Sources/Compatibility.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Compatibility.swift)                                                                                                                            | `ALTSigner`, `ALTCertificate`, `isPKCS12`, `encryptedP12Data`                                                                                                                      | ALT aliases and compatibility adapters                   | 2,4,9,22          |
| <a id="s05"></a>S05 | SS: [Sources/Models/KeyStore.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/KeyStore.swift)                                                                                                                        | `KeyStore`, `exportP12`                                                                                                                                                            | In-memory identity and P12 conversion                    | 4,8–9             |
| <a id="s06"></a>S06 | SS: [Sources/Certificates/PKCS12Parser.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Certificates/PKCS12Parser.swift)                                                                                                    | `PKCS12Parser`, `extract`, `createUnencrypted`                                                                                                                                     | PKCS#12 adapters                                         | 4,9,16            |
| <a id="s07"></a>S07 | SS: [Sources/Certificates/CertificateParser.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Certificates/CertificateParser.swift)                                                                                          | `CertificateParser`, `extractDER`, `extractX509`                                                                                                                                   | PEM/DER/X509 adapters                                    | 4,8,16            |
| <a id="s08"></a>S08 | SS: [Sources/Models/X509Certificate.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/X509Certificate.swift)                                                                                                          | `X509Certificate`, `MetadataKey`, `CertificateEndpoint`                                                                                                                            | X509 metadata/endpoints                                  | 4,8               |
| <a id="s09"></a>S09 | SS: [Sources/Models/CertificateRequest.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/CertificateRequest.swift)                                                                                                    | `CertificateRequest`, `CSRSubject`, `CSRBuilder`                                                                                                                                   | CSR and key generation adapter                           | 4,8,16            |
| <a id="s10"></a>S10 | SS: [Sources/Models/InfoPlistParser.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/InfoPlistParser.swift)                                                                                                          | `InfoPlistParser`, `deepMerge`, `sanitizeBundleID`                                                                                                                                 | Info.plist parsing/mutation                              | 4,12              |
| <a id="s11"></a>S11 | SS: [Sources/Archiver/Archive.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Archiver/Archive.swift)                                                                                                                      | `Archive`, `Reader`, `Writer`, `parseCentralDirectory`, `extractData`                                                                                                              | ZIP container and libdeflate integration                 | 4,7,17–21         |
| <a id="s12"></a>S12 | SS: [Sources/Archiver/FileManagerZip.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Archiver/FileManagerZip.swift)                                                                                                        | `unzipArchive`, `unzipAppBundle`, `zipAppBundle`, `zipDirectory`                                                                                                                   | IPA/directory archive helpers                            | 4,7,17–19         |
| <a id="s13"></a>S13 | SS: [Sources/Models/ProvisioningProfile.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/ProvisioningProfile.swift)                                                                                                  | `ProvisioningProfile`, `dictionary`, `fromEncodedData`                                                                                                                             | Profile XML parsing and metadata                         | 4,10,21           |
| <a id="s14"></a>S14 | SS: [Sources/SideSign.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/SideSign.swift)                                                                                                                                      | `isSuccess`, `safeStatusCode`                                                                                                                                                      | Platform/HTTP compatibility                              | 3,4,19            |
| <a id="s15"></a>S15 | SS: [Sources/DeveloperPortal/DeveloperPortalAPI.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/DeveloperPortal/DeveloperPortalAPI.swift)                                                                                  | `DeveloperPortalAPI`, `DeveloperPortal`, `TwoFactorRequest`, `TwoFactorResponse`, `AccountRepairDecision`, `sendServicesRequest`                                                   | Portal protocol, callbacks and transports                | 4,20,22,24        |
| <a id="s16"></a>S16 | SS: [Sources/DeveloperPortal/Authentication.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/DeveloperPortal/Authentication.swift)                                                                                          | `authenticate`, `handle2FARequest`, `fetchAuthToken`, `verifyServerProof`, `PushedCodeState`                                                                                       | GSA, SRP, 2FA and token flow                             | 4,16,20–22        |
| <a id="s17"></a>S17 | SS: [Sources/DeveloperPortal/Certificates.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/DeveloperPortal/Certificates.swift)                                                                                              | `fetchCertificates`, `addCertificate`, `revokeCertificate`                                                                                                                         | Certificate request lifecycle                            | 4,8,22            |
| <a id="s18"></a>S18 | SS: [Sources/DeveloperPortal/Profiles.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/DeveloperPortal/Profiles.swift)                                                                                                      | `listProvisioningProfiles`, `downloadProvisioningProfile`, `createProvisioningProfile`, `updateProvisioningProfile`, `deleteProvisioningProfile`                                   | Team/manual profile lifecycle                            | 4,10,22           |
| <a id="s19"></a>S19 | SS: [Sources/DeveloperPortal/AppIDs.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/DeveloperPortal/AppIDs.swift)                                                                                                          | `fetchAppIDs`, `addAppID`, `updateAppID`, `deleteAppID`                                                                                                                            | App ID CRUD/features                                     | 4,22              |
| <a id="s20"></a>S20 | SS: [Sources/DeveloperPortal/AppGroups.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/DeveloperPortal/AppGroups.swift)                                                                                                    | `fetchAppGroups`, `assignAppGroups`, `updateAppGroup`                                                                                                                              | Group CRUD/assignment                                    | 4,22              |
| <a id="s21"></a>S21 | SS: [Sources/DeveloperPortal/Devices.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/DeveloperPortal/Devices.swift)                                                                                                        | `fetchDevices`, `registerDevice`, `updateDevice`, `disableDevice`, `deleteDevice`                                                                                                  | Registered-device operations                             | 4,22              |
| <a id="s22"></a>S22 | SS: [Sources/DeveloperPortal/AuthDevices.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/DeveloperPortal/AuthDevices.swift)                                                                                                | `fetchAuthDevices`, `removeAuthDevice`                                                                                                                                             | Trusted-account device operations                        | 4,22              |
| <a id="s23"></a>S23 | SS: [Sources/DeveloperPortal/Teams.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/DeveloperPortal/Teams.swift)                                                                                                            | `fetchTeams`                                                                                                                                                                       | Team/account association                                 | 4,22              |
| <a id="s24"></a>S24 | SS: [Sources/Anisette/AnisetteDataManager.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Anisette/AnisetteDataManager.swift)                                                                                              | `AnisetteDataManager`, `AnisetteMode`, `ODAInfo`, `ODAValue`, `AnisetteServerItem`, `AnisetteServerData`, `AnisetteError`, `fetchAnisetteDataWithFailover`, `downloadAndCacheLibs` | Anisette modes/cache/library acquisition                 | 4,18,20–24        |
| <a id="s25"></a>S25 | SS: [Sources/Anisette/RemoteAnisetteDataProvider.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Anisette/RemoteAnisetteDataProvider.swift)                                                                                | `RemoteAnisetteDataProvider`, `getAnisetteHeaders`, `startProvision`, `endProvision`                                                                                               | Remote provider HTTP/WebSocket state                     | 4,18,22           |
| <a id="s26"></a>S26 | SS: [Sources/SideSignHeaders.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/SideSignHeaders.swift)                                                                                                                        | `SideSignHeaders`, `GrandSlam`, `AppleAuth`, `DeveloperServices`                                                                                                                   | Editable protocol headers                                | 4,24              |
| <a id="s27"></a>S27 | SS: [Sources/Constants.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Constants.swift)                                                                                                                                    | `Constants`, `GrandSlamAuthErrorCodes`, `DeveloperPortalResultCodes`, `HTTPStatusCodes`, `UIDeviceFamilyCodes`                                                                     | Protocol/status/storage constants                        | 4,22,24           |
| <a id="s28"></a>S28 | SS: [Sources/Models/Account.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/Account.swift)                                                                                                                          | `Account`                                                                                                                                                                          | Identity/session/device model constructors               | 4,22              |
| S28                 | SS: [Sources/Models/AuthDevice.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/AuthDevice.swift)                                                                                                                    | `AuthDevice`                                                                                                                                                                       | Identity/session/device model constructors               | 4,22              |
| S28                 | SS: [Sources/Models/AuthSession.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/AuthSession.swift)                                                                                                                  | `AuthSession`                                                                                                                                                                      | Identity/session/device model constructors               | 4,22              |
| S28                 | SS: [Sources/Models/Device.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/Device.swift)                                                                                                                            | `Device`, `DeviceType`, `OperatingSystemVersion`                                                                                                                                   | Identity/session/device model constructors               | 4,22              |
| S28                 | SS: [Sources/Models/DeviceData.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/DeviceData.swift)                                                                                                                    | `DeviceData`                                                                                                                                                                       | Identity/session/device model constructors               | 4,22              |
| S28                 | SS: [Sources/Models/Session.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/Session.swift)                                                                                                                          | `Session`, `isValid`                                                                                                                                                               | Identity/session/device model constructors               | 4,22              |
| S28                 | SS: [Sources/Models/Team.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/Team.swift)                                                                                                                                | `Team`, `TeamType`, `allowedFeatures`                                                                                                                                              | Identity/session/device model constructors               | 4,22              |
| <a id="s29"></a>S29 | SS: [Sources/Models/Entitlement.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/Entitlement.swift)                                                                                                                  | `Entitlement`, `EntitlementValueType`, `defaultTemplate`                                                                                                                           | Entitlement/feature vocabulary and policy tables         | 4,11,22           |
| S29                 | SS: [Sources/Models/Feature.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/Feature.swift)                                                                                                                          | `Feature`, `freeFeatures`                                                                                                                                                          | Entitlement/feature vocabulary and policy tables         | 4,11,22           |
| <a id="s30"></a>S30 | SS: [Sources/Models/CertificateType.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/CertificateType.swift)                                                                                                          | `CertificateType`, `Category`                                                                                                                                                      | Certificate/profile type mappings                        | 4,8,10,22,24      |
| S30                 | SS: [Sources/Models/ProfileType.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/ProfileType.swift)                                                                                                                  | `ProfileType`, `ProfileManagementStyle`                                                                                                                                            | Certificate/profile type mappings                        | 4,8,10,22,24      |
| <a id="s31"></a>S31 | SS: [Sources/DeveloperPortal/AuthModels.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/DeveloperPortal/AuthModels.swift)                                                                                                  | `ClientPayload`, `SRPInitRequest`, `SRPCompleteRequest`, `AppTokensRequest`, `GrandSlamStatus`, `GrandSlamAuthResponse`, `AssignAppGroupsRequest`                                  | Wire DTOs and portal response decoding                   | 4,22              |
| S31                 | SS: [Sources/Models/DeveloperPortalResponses.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/DeveloperPortalResponses.swift)                                                                                        | `AppIDPayload`, `ListedProvisioningProfile`, `ListedProfileResponse`, `DownloadedProfileDetails`, `ProfileResponse`, `toProvisioningProfile`                                       | Wire DTOs and portal response decoding                   | 4,10,22           |
| <a id="s32"></a>S32 | SS: [Sources/Models/AppGroup.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/AppGroup.swift)                                                                                                                        | `AppGroup`                                                                                                                                                                         | App/group portal models                                  | 4,22              |
| S32                 | SS: [Sources/Models/AppID.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/AppID.swift)                                                                                                                              | `AppID`                                                                                                                                                                            | App/group portal models                                  | 4,22              |
| <a id="s33"></a>S33 | SS: [Sources/Models/Errors.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/Errors.swift)                                                                                                                            | `DeveloperPortalError`, `ServerError`, `SignerError`, `CertificateError`                                                                                                           | Errors and raw-payload descriptions                      | 4,20–21           |
| <a id="s34"></a>S34 | SS: [Sources/Models/AnisetteData.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/AnisetteData.swift)                                                                                                                | `AnisetteData`, `toRequestHeaders`                                                                                                                                                 | Anisette header value conversions                        | 4,22              |
| <a id="s35"></a>S35 | SS: [Tests/SideSignTests/SideSignTests.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Tests/SideSignTests/SideSignTests.swift)                                                                                                    | `SideSignTests`, `archiveStoreRoundtrip`, `archiveDeflateRoundtrip`, `certificateRequestCSRGeneration`                                                                             | Existing test source; not executed                       | 3,26              |
| <a id="s36"></a>S36 | SS: [CLI/CommandContext.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/CLI/CommandContext.swift)                                                                                                                                  | `CLIError`, `SignContext`, `PortalRequestContext`                                                                                                                                  | Separate CLI parsing, signing/inspection and persistence | 2–4,12,18,22,25   |
| S36                 | SS: [CLI/CommandHandler.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/CLI/CommandHandler.swift)                                                                                                                                  | `CommandHandler`, `handleSign`, `handleVerify`                                                                                                                                     | Separate CLI parsing, signing/inspection and persistence | 2–4,12,18,22,25   |
| S36                 | SS: [CLI/DeviceDataManager.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/CLI/DeviceDataManager.swift)                                                                                                                            | `DeviceDataManager`, `DeviceDataError`                                                                                                                                             | Separate CLI parsing, signing/inspection and persistence | 2–4,12,18,22,25   |
| S36                 | SS: [CLI/PortalCommandsParser.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/CLI/PortalCommandsParser.swift)                                                                                                                      | `PortalCommandsParser`                                                                                                                                                             | Separate CLI parsing, signing/inspection and persistence | 2–4,12,18,22,25   |
| S36                 | SS: [CLI/SecureInput.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/CLI/SecureInput.swift)                                                                                                                                        | `SecureInput`                                                                                                                                                                      | Separate CLI parsing, signing/inspection and persistence | 2–4,12,18,22,25   |
| S36                 | SS: [CLI/SessionManager.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/CLI/SessionManager.swift)                                                                                                                                  | `SessionManager`, `SessionStorageError`                                                                                                                                            | Separate CLI parsing, signing/inspection and persistence | 2–4,12,18,22,25   |
| S36                 | SS: [CLI/main.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/CLI/main.swift)                                                                                                                                                      | `printUsage`, `main`                                                                                                                                                               | Separate CLI parsing, signing/inspection and persistence | 2–4,12,18,22,25   |
| <a id="s37"></a>S37 | SS: [build.sh](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/build.sh)                                                                                                                                                                  | Manifest, script or prose; no code symbol asserted                                                                                                                                 | Build/usage scripts; not executed                        | 2–3               |
| S37                 | SS: [sample-usages.sh](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/sample-usages.sh)                                                                                                                                                  | Manifest, script or prose; no code symbol asserted                                                                                                                                 | Build/usage scripts; not executed                        | 2–3               |
| <a id="s38"></a>S38 | SS: [README.md](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/README.md)                                                                                                                                                                | Manifest, script or prose; no code symbol asserted                                                                                                                                 | License/attribution and README claims                    | 1,23              |
| <a id="s39"></a>S39 | SS: [Sources/Logging.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Logging.swift)                                                                                                                                        | `SideSignLogging`, `debugLog`, `verboseLog`, `sanitizeHeadersForLogging`, `sanitizeTokens`                                                                                         | Logging and sanitization                                 | 4,21,24           |
| <a id="t01"></a>T01 | ST: [SideStore/Core/Operations/OperationStepDefinition.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/OperationStepDefinition.swift)                                                                   | `PipelineStepDefinition`, `install`, `resign`, `refresh`                                                                                                                           | Pipeline ordering                                        | 1,22,25           |
| <a id="t02"></a>T02 | ST: [SideStore/Core/Operations/PipelineOperations/ResignAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/ResignAppOperation.swift)                                       | `ResignAppOperation`, `prepareAppBundle`, `resignAppBundle`, `rewrittenTaskSchedulerIdentifiers`                                                                                   | Stage/plist/ID mutation and signer entry                 | 6,12,19,22        |
| <a id="t03"></a>T03 | ST: [SideStore/Core/Operations/PipelineOperations/FetchProvisioningProfilesOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/FetchProvisioningProfilesOperation.swift)       | `FetchProvisioningProfilesOperation`, `provisionAndFetchProfile`, `updateFeatures`, `updateAppGroups`, `adjustedGroupIdentifier`                                                   | App/group/profile orchestration                          | 10–12,22          |
| T03                 | ST: [SideStore/Core/Operations/PipelineOperations/PrepareAppExtensionBundleIDsOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/PrepareAppExtensionBundleIDsOperation.swift) | `PrepareAppExtensionBundleIDsOperation`, `appexBundleIds`                                                                                                                          | App/group/profile orchestration                          | 12,22             |
| <a id="t04"></a>T04 | ST: [SideStore/Core/Operations/PipelineOperations/CreateIpaOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/CreateIpaOperation.swift)                                       | `CreateIpaOperation`, `zipAppBundle`                                                                                                                                               | Conditional IPA packaging                                | 7,22              |
| <a id="t05"></a>T05 | ST: [SideStore/Core/Operations/PipelineOperations/StageAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/StageAppOperation.swift)                                         | `StageAppOperation`                                                                                                                                                                | IPA import/helper staging                                | 7,18,22           |
| T05                 | ST: [SideStore/Core/Operations/PipelineOperations/StageBackupAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/StageBackupAppOperation.swift)                             | `StageBackupAppOperation`, `unzipAppBundle`                                                                                                                                        | IPA import/helper staging                                | 7,18,22           |
| T05                 | ST: [SideStore/Core/Operations/StandaloneOperations/DownloadAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/DownloadAppOperation.swift)                               | `DownloadAppOperation`, `unzipAppBundle`                                                                                                                                           | IPA import/helper staging                                | 7,18,22           |
| <a id="t06"></a>T06 | ST: [SideStore/Core/Certificates/CertificateManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Certificates/CertificateManager.swift)                                                                         | `CertificateManager`                                                                                                                                                               | Identity storage/P12 adapters                            | 8–9,22            |
| T06                 | ST: [SideStore/Core/Certificates/CertificateStore.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Certificates/CertificateStore.swift)                                                                             | `CertificateStore`                                                                                                                                                                 | Identity storage/P12 adapters                            | 8–9,22            |
| T06                 | ST: [SideStore/Core/Operations/PipelineOperations/CacheSigningCertOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/CacheSigningCertOperation.swift)                         | `CacheSigningCertOperation`                                                                                                                                                        | Identity storage/P12 adapters                            | 22                |
| T06                 | ST: [SideStore/Core/Operations/PipelineOperations/UpdateAppCertificateOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/UpdateAppCertificateOperation.swift)                 | `UpdateAppCertificateOperation`                                                                                                                                                    | Identity storage/P12 adapters                            | 22                |
| <a id="t07"></a>T07 | ST: [SideStore/Core/Auth/AuthManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Auth/AuthManager.swift)                                                                                                       | `AuthManager`, `getAuthenticatedSession`, `signIn`                                                                                                                                 | Session/team and portal proxy                            | 22                |
| T07                 | ST: [SideStore/Core/Auth/DeveloperPortalProxy.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Auth/DeveloperPortalProxy.swift)                                                                                     | `DeveloperPortalProxy`, `DeveloperPortalProxyWithAuth`, `signIn`                                                                                                                   | Session/team and portal proxy                            | 4,22              |
| <a id="t08"></a>T08 | ST: [SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift)                                         | `SignInOperation`, `signIn`                                                                                                                                                        | User sign-in flow                                        | 22                |
| <a id="t09"></a>T09 | ST: [SideStore/Core/Auth/Flows/CertificateProvisioningFlow.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Auth/Flows/CertificateProvisioningFlow.swift)                                                           | `CertificateProvisioningFlow`                                                                                                                                                      | Certificate/device policy                                | 8,22              |
| T09                 | ST: [SideStore/Core/Auth/Flows/DeviceRegistrationFlow.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Auth/Flows/DeviceRegistrationFlow.swift)                                                                     | `DeviceRegistrationFlow`                                                                                                                                                           | Certificate/device policy                                | 8,22              |
| <a id="t10"></a>T10 | ST: [SideStore/Core/Certificates/CodeSignValidator.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Certificates/CodeSignValidator.swift)                                                                           | `CodeSignValidator`, `validate`                                                                                                                                                    | App/certificate validation                               | 8,20,22           |
| T10                 | ST: [SideStore/Core/Certificates/OCSPValidator.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Certificates/OCSPValidator.swift)                                                                                   | `OCSPValidator`                                                                                                                                                                    | App/certificate validation                               | 8,20,22           |
| T10                 | ST: [SideStore/Core/Operations/PipelineOperations/VerifyAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/VerifyAppOperation.swift)                                       | `VerifyAppOperation`, `verifyHash`                                                                                                                                                 | App/certificate validation                               | 8,20,22           |
| T10                 | ST: [SideStore/Core/Operations/PipelineOperations/VerifyCertificateOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/VerifyCertificateOperation.swift)                       | `VerifyCertificateOperation`, `ocspCheck`                                                                                                                                          | App/certificate validation                               | 8,20,22           |
| <a id="t11"></a>T11 | ST: [SideStore/Core/Anisette/AnisetteConfigManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Anisette/AnisetteConfigManager.swift)                                                                           | `AnisetteConfigManager`                                                                                                                                                            | Provider selection/ADI persistence                       | 22,24             |
| T11                 | ST: [SideStore/Core/Anisette/AnisetteProvider.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Anisette/AnisetteProvider.swift)                                                                                     | `AnisetteProvider`                                                                                                                                                                 | Provider selection/ADI persistence                       | 22,24             |
| T11                 | ST: [SideStore/Core/Anisette/OnDeviceAnisetteManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Anisette/OnDeviceAnisetteManager.swift)                                                                       | `OnDeviceAnisetteManager`                                                                                                                                                          | Provider selection/ADI persistence                       | 22,24             |
| <a id="t12"></a>T12 | ST: [SideStore/Core/Auth/SideSignConfigManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Auth/SideSignConfigManager.swift)                                                                                   | `SideSignConfigManager`, `loadConfig`, `saveConfig`                                                                                                                                | Header config persistence                                | 22,24             |
| <a id="t13"></a>T13 | ST: [SideStore/Core/Operations/PipelineOperations/PatchInfoPlistOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/PatchInfoPlistOperation.swift)                             | `PatchInfoPlistOperation`, `customEntitlementsByBundleID`                                                                                                                          | Customizations/requested entitlements                    | 11,22             |
| T13                 | ST: [SideStore/Core/Operations/PipelineOperations/UserCustomizationOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/UserCustomizationOperation.swift)                       | `UserCustomizationOperation`, `customEntitlementsByBundleID`                                                                                                                       | Customizations/requested entitlements                    | 11,22             |
| <a id="t14"></a>T14 | ST: [SideStore/Core/Operations/PipelineOperations/InstallAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/InstallAppOperation.swift)                                     | `InstallAppOperation`                                                                                                                                                              | Profile refresh/device install                           | 1,22,25           |
| T14                 | ST: [SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift)                                     | `RefreshAppOperation`                                                                                                                                                              | Profile refresh/device install                           | 1,22,25           |
| T14                 | ST: [SideStore/Core/Operations/PipelineOperations/SendAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/SendAppOperation.swift)                                           | `SendAppOperation`                                                                                                                                                                 | Profile refresh/device install                           | 1,22,25           |
| <a id="t15"></a>T15 | ST: [AltStore/Core/Components/Keychain.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Components/Keychain.swift)                                                                                                   | `Keychain`, `isPKCS12`                                                                                                                                                             | Keychain/migration                                       | 22                |
| <a id="t16"></a>T16 | ST: [SideStore/Views/Settings/Advanced/DeveloperServices/DeveloperServicesViewModel.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/DeveloperServices/DeveloperServicesViewModel.swift)         | `DeveloperServicesViewModel`, `createProvisioningProfile`, `deleteDevice`                                                                                                          | Advanced portal consumers                                | 22                |
| <a id="t17"></a>T17 | ST: [SideStore/Views/Settings/Advanced/Certificates/CertificateExporter.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Certificates/CertificateExporter.swift)                                 | `CertificateExporter`, `shareP12`                                                                                                                                                  | Identity import/export UI                                | 9,22              |
| T17                 | ST: [SideStore/Views/Settings/Advanced/Certificates/CertificatesViewModel.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Certificates/CertificatesViewModel.swift)                             | `CertificatesViewModel`, `validateAndFormatPrivateKey`                                                                                                                             | Identity import/export UI                                | 9,22              |
| <a id="t18"></a>T18 | ST: [SideStore/Views/Components/BundleResourceBrowserView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Components/BundleResourceBrowserView.swift)                                                             | `BundleResourceBrowserView`                                                                                                                                                        | Inspection/customization UI                              | 22                |
| T18                 | ST: [SideStore/Views/Components/CodeResourcesViewer.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Components/CodeResourcesViewer.swift)                                                                         | `CodeResourcesViewer`                                                                                                                                                              | Inspection/customization UI                              | 22                |
| T18                 | ST: [SideStore/Views/Components/EntitlementsCustomizationViewModel.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Components/EntitlementsCustomizationViewModel.swift)                                           | `EntitlementsCustomizationViewModel`                                                                                                                                               | Inspection/customization UI                              | 22                |
| T18                 | ST: [SideStore/Views/Components/MachOResourceViewer.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Components/MachOResourceViewer.swift)                                                                         | `MachOResourceViewer`                                                                                                                                                              | Inspection/customization UI                              | 22                |
| <a id="t19"></a>T19 | ST: [SideStore/Core/Operations/OperationContexts.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/OperationContexts.swift)                                                                               | `temporaryDirectory`                                                                                                                                                               | Execution/context/errors                                 | 18,22             |
| T19                 | ST: [SideStore/Core/Operations/PipelineExecutor.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineExecutor.swift)                                                                                 | `PipelineExecutor`                                                                                                                                                                 | Execution/context/errors                                 | 18,22             |
| T19                 | ST: [SideStore/Core/Operations/PipelineRunner.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineRunner.swift)                                                                                     | `PipelineRunner`                                                                                                                                                                   | Execution/context/errors                                 | 18,22             |
| <a id="t20"></a>T20 | ST: [SideStore/Core/Operations/PipelineOperations/EmbedSigningCertOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/EmbedSigningCertOperation.swift)                         | `EmbedSigningCertOperation`, `ALTCertificate.p12`                                                                                                                                  | Identity embedding                                       | 9,21–22           |
| <a id="t21"></a>T21 | ST: [AltStore/App IDs/AppIDsViewController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/App%20IDs/AppIDsViewController.swift)                                                                                         | `AppIDsViewController`                                                                                                                                                             | App ID sync/UI                                           | 22                |
| T21                 | ST: [SideStore/Core/Operations/StandaloneOperations/SyncAppIDsOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/SyncAppIDsOperation.swift)                                 | `SyncAppIDsOperation`, `fetchAppIDs`                                                                                                                                               | App ID sync/UI                                           | 22                |
| <a id="t22"></a>T22 | ST: [SideStore/Core/Profiles/ProfileManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Profiles/ProfileManager.swift)                                                                                         | `ProfileManager`                                                                                                                                                                   | Local profile management                                 | 22                |
| <a id="t23"></a>T23 | ST: [AltStore/My Apps/MyAppsViewController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/My%20Apps/MyAppsViewController.swift)                                                                                         | `MyAppsViewController`, `zipDirectory`                                                                                                                                             | Backup ZIP consumers                                     | 22                |
| T23                 | ST: [SideStore/Utils/importexport/ImportExport.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Utils/importexport/ImportExport.swift)                                                                                   | `unzipArchive`                                                                                                                                                                     | Backup ZIP consumers                                     | 22                |
| <a id="t24"></a>T24 | ST: [AltStore/AppDelegate.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/AppDelegate.swift)                                                                                                                             | `AppDelegate`, `setLogging`                                                                                                                                                        | Launch/settings logging controls                         | 22                |
| T24                 | ST: [AltStore/Settings/SettingsViewController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Settings/SettingsViewController.swift)                                                                                     | `SettingsViewController`, `setLogging`                                                                                                                                             | Launch/settings logging controls                         | 22                |
| T24                 | ST: [SideStore/Views/Settings/Diagnostics/DeveloperOptionsView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Diagnostics/DeveloperOptionsView.swift)                                                   | `DeveloperOptionsView`, `setLogging`                                                                                                                                               | Launch/settings logging controls                         | 22                |
| <a id="t25"></a>T25 | ST: [AltStore/App Detail/AppViewController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/App%20Detail/AppViewController.swift)                                                                                         | `AppViewController`, `downloadApp`                                                                                                                                                 | User/action entry                                        | 22                |
| T25                 | ST: [AltStore/Managing Apps/AppManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Managing%20Apps/AppManager.swift)                                                                                                 | `AppManager`                                                                                                                                                                       | User/action entry                                        | 22                |
| <a id="d01"></a>D01 | CS: [Package.swift](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Package.swift)                                                                                                                                                       | `Package`                                                                                                                                                                          | CodeSignKit manifest                                     | 3,23              |
| <a id="d02"></a>D02 | GS: [Package.swift](https://github.com/mahee96/GSACryptoKit/blob/eae2590eaf17fe98ce9c76b3ec2bd42b780eb123/Package.swift)                                                                                                                                                      | `Package`                                                                                                                                                                          | GSA manifest                                             | 3,23              |
| <a id="d03"></a>D03 | AK: [Package.swift](https://github.com/mahee96/AnisetteKit/blob/db8b41022697b6c19be8a5f01a1ce834145a2a26/Package.swift)                                                                                                                                                       | `Package`                                                                                                                                                                          | Anisette/native manifest                                 | 3,23              |
| D03                 | AK: [Sources/Constants.swift](https://github.com/mahee96/AnisetteKit/blob/db8b41022697b6c19be8a5f01a1ce834145a2a26/Sources/Constants.swift)                                                                                                                                   | `AnisetteConstants`, `defaultClientInfo`, `defaultUserAgent`, `requiredNames`                                                                                                      | Anisette/native manifest                                 | 23–24             |
| <a id="d04"></a>D04 | LD: [Package.swift](https://github.com/SideStore/libdeflate/blob/da6c7dae03b78dc71af973664575e4209786fbfe/Package.swift)                                                                                                                                                      | `Package`                                                                                                                                                                          | libdeflate C manifest                                    | 3,23              |
| <a id="d05"></a>D05 | CS: [Sources/CodeSigner.swift](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/CodeSigner.swift)                                                                                                                                 | `CodeSigner`, `sign`, `signItem`, `collectEmbeddedItems`                                                                                                                           | Target discovery/signing                                 | 6,13–15           |
| <a id="d06"></a>D06 | CS: [Sources/CodeResourcesBuilder.swift](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/CodeResourcesBuilder.swift)                                                                                                             | `CodeResourcesBuilder`, `build`                                                                                                                                                    | Resource seal/discovery rules                            | 14–15             |
| D06                 | CS: [Sources/Constants.swift](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/Constants.swift)                                                                                                                                   | `bundleExtensions`, `defaultCodeResourcesRules2`                                                                                                                                   | Resource seal/discovery rules                            | 14–15             |
| <a id="d07"></a>D07 | CS: [Sources/CodeDirectoryBuilder.swift](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/CodeDirectoryBuilder.swift)                                                                                                             | `CodeDirectoryBuilder`                                                                                                                                                             | Mach-O/CodeDirectory/options/errors                      | 13,16             |
| D07                 | CS: [Sources/CodeSignerTypes.swift](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/CodeSignerTypes.swift)                                                                                                                       | `CodeSignerError`, `CodeSigningOptions`                                                                                                                                            | Mach-O/CodeDirectory/options/errors                      | 13,20,24          |
| D07                 | CS: [Sources/MachOSigner.swift](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/MachOSigner.swift)                                                                                                                               | `MachOSigner`, `signThinBinary`, `signFatBinary`                                                                                                                                   | Mach-O/CodeDirectory/options/errors                      | 13,16             |
| <a id="d08"></a>D08 | CS: [Sources/CMSSigner.swift](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/CMSSigner.swift)                                                                                                                                   | `CMSSigner`, `sign`, `AppleWWDRCertPEM`                                                                                                                                            | RSA CMS/chain boundary                                   | 8,13,16           |
| <a id="d09"></a>D09 | CS: [Sources/PKCS12Builder.swift](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/PKCS12Builder.swift)                                                                                                                           | `PKCS12Builder`                                                                                                                                                                    | P12 import/export boundary                               | 9,16,21           |
| D09                 | CS: [Sources/PKCS12Parser.swift](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/PKCS12Parser.swift)                                                                                                                             | `PKCS12Parser`                                                                                                                                                                     | P12 import/export boundary                               | 9,16,21           |
| <a id="d10"></a>D10 | CS: [Sources/CSRBuilder.swift](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/CSRBuilder.swift)                                                                                                                                 | `CSRBuilder`, `CSRSubject`, `generate`                                                                                                                                             | RSA/CSR boundary                                         | 8,16              |
| <a id="d11"></a>D11 | AK: [LICENSE](https://github.com/mahee96/AnisetteKit/blob/db8b41022697b6c19be8a5f01a1ce834145a2a26/LICENSE)                                                                                                                                                                   | Manifest, script or prose; no code symbol asserted                                                                                                                                 | License text headers/native crypto target                | 23                |
| D11                 | ASN: [LICENSE.txt](https://github.com/apple/swift-asn1/blob/9f542610331815e29cc3821d3b6f488db8715517/LICENSE.txt)                                                                                                                                                             | Manifest, script or prose; no code symbol asserted                                                                                                                                 | License text headers/native crypto target                | 23                |
| D11                 | CR: [LICENSE.txt](https://github.com/apple/swift-crypto/blob/bb4ba815dab96d4edc1e0b86d7b9acf9ff973a84/LICENSE.txt)                                                                                                                                                            | Manifest, script or prose; no code symbol asserted                                                                                                                                 | License text headers/native crypto target                | 23                |
| D11                 | CR: [Package.swift](https://github.com/apple/swift-crypto/blob/bb4ba815dab96d4edc1e0b86d7b9acf9ff973a84/Package.swift)                                                                                                                                                        | `CCryptoBoringSSL`, `CryptoExtras`                                                                                                                                                 | License text headers/native crypto target                | 23                |
| D11                 | CS: [LICENSE](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/LICENSE)                                                                                                                                                                   | Manifest, script or prose; no code symbol asserted                                                                                                                                 | License text headers/native crypto target                | 23                |
| D11                 | GS: [LICENSE](https://github.com/mahee96/GSACryptoKit/blob/eae2590eaf17fe98ce9c76b3ec2bd42b780eb123/LICENSE)                                                                                                                                                                  | Manifest, script or prose; no code symbol asserted                                                                                                                                 | License text headers/native crypto target                | 23                |
| D11                 | LD: [COPYING](https://github.com/SideStore/libdeflate/blob/da6c7dae03b78dc71af973664575e4209786fbfe/COPYING)                                                                                                                                                                  | Manifest, script or prose; no code symbol asserted                                                                                                                                 | License text headers/native crypto target                | 23                |

[D01]: #d01

[D02]: #d02

[D03]: #d03

[D04]: #d04

[D05]: #d05

[D06]: #d06

[D07]: #d07

[D08]: #d08

[D09]: #d09

[D10]: #d10

[D11]: #d11

[S01]: #s01

[S02]: #s02

[S03]: #s03

[S04]: #s04

[S05]: #s05

[S06]: #s06

[S07]: #s07

[S08]: #s08

[S09]: #s09

[S10]: #s10

[S11]: #s11

[S12]: #s12

[S13]: #s13

[S14]: #s14

[S15]: #s15

[S16]: #s16

[S17]: #s17

[S18]: #s18

[S19]: #s19

[S20]: #s20

[S21]: #s21

[S22]: #s22

[S23]: #s23

[S24]: #s24

[S25]: #s25

[S26]: #s26

[S27]: #s27

[S28]: #s28

[S29]: #s29

[S30]: #s30

[S31]: #s31

[S32]: #s32

[S33]: #s33

[S34]: #s34

[S35]: #s35

[S36]: #s36

[S37]: #s37

[S38]: #s38

[S39]: #s39

[T01]: #t01

[T02]: #t02

[T03]: #t03

[T04]: #t04

[T05]: #t05

[T06]: #t06

[T07]: #t07

[T08]: #t08

[T09]: #t09

[T10]: #t10

[T11]: #t11

[T12]: #t12

[T13]: #t13

[T14]: #t14

[T15]: #t15

[T16]: #t16

[T17]: #t17

[T18]: #t18

[T19]: #t19

[T20]: #t20

[T21]: #t21

[T22]: #t22

[T23]: #t23

[T24]: #t24

[T25]: #t25

### 27.1 Complete explicit SideStore import-site inventory

This table records every tracked Swift file outside submodules with an explicit SideSign import.
The token column is a textual navigation aid, not a compiler-resolved call inventory. Member-inferred calls and
compatibility aliases must be interpreted through the inspected call chains in section 22; imports alone do not
establish use of every package capability. Every listed path/token exists in the pinned consumer source.

| Official SideStore path                                                                                                                                                                                                                                                                       | SideSign type/entry tokens found                                                                                                                                                                                                                                                                   |
|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| [AltStore/App IDs/AppIDsViewController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/App%20IDs/AppIDsViewController.swift)                                                                                                             | `ALTTeam`, `AppID`                                                                                                                                                                                                                                                                                 |
| [AltStore/AppDelegate.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/AppDelegate.swift)                                                                                                                                                 | `AltSign`, `Anisette`, `Error`, `setLogging`                                                                                                                                                                                                                                                       |
| [AltStore/Authentication/AuthenticationViewController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Authentication/AuthenticationViewController.swift)                                                                                 | `ALTAccount`, `ALTAppleAPISession`, `Account`, `DeveloperPortalError`, `Error`                                                                                                                                                                                                                     |
| [AltStore/Authentication/ResignAltStoreViewController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Authentication/ResignAltStoreViewController.swift)                                                                                 | `Error`                                                                                                                                                                                                                                                                                            |
| [AltStore/Authentication/SelectTeamViewController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Authentication/SelectTeamViewController.swift)                                                                                         | `ALTTeam`, `Error`                                                                                                                                                                                                                                                                                 |
| [AltStore/Core/Components/Keychain.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Components/Keychain.swift)                                                                                                                       | `ALTCertificate`, `ALTX509Certificate`, `Anisette`, `isPKCS12`                                                                                                                                                                                                                                     |
| [AltStore/Core/Model/Account.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Model/Account.swift)                                                                                                                                   | `ALTAccount`, `Account`, `Team`                                                                                                                                                                                                                                                                    |
| [AltStore/Core/Model/AppID.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Model/AppID.swift)                                                                                                                                       | `ALTAppID`, `ALTFeature`, `AppID`, `Team`                                                                                                                                                                                                                                                          |
| [AltStore/Core/Model/AppPermission.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Model/AppPermission.swift)                                                                                                                       | `ALTEntitlement`                                                                                                                                                                                                                                                                                   |
| [AltStore/Core/Model/AppScreenshot.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Model/AppScreenshot.swift)                                                                                                                       | `ALTDeviceType`, `Error`                                                                                                                                                                                                                                                                           |
| [AltStore/Core/Model/DatabaseManager/DatabaseManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Model/DatabaseManager/DatabaseManager.swift)                                                                                   | `ALTApplication`, `ALTEntitlement`, `ALTError`, `Account`, `Error`, `Team`                                                                                                                                                                                                                         |
| [AltStore/Core/Model/InstalledApp.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Model/InstalledApp.swift)                                                                                                                         | `ALTApplication`, `ALTError`, `ALTProvisioningProfile`, `Error`, `InfoPlistParser`, `Team`                                                                                                                                                                                                         |
| [AltStore/Core/Model/InstalledExtension.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Model/InstalledExtension.swift)                                                                                                             | `ALTApplication`, `ALTError`, `ALTProvisioningProfile`                                                                                                                                                                                                                                             |
| [AltStore/Core/Model/MergePolicies/MergePolicy.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Model/MergePolicies/MergePolicy.swift)                                                                                               | `Error`                                                                                                                                                                                                                                                                                            |
| [AltStore/Core/Model/Migrations/Policies/InstalledAppPolicy.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Model/Migrations/Policies/InstalledAppPolicy.swift)                                                                     | `ALTTeamType`, `Team`                                                                                                                                                                                                                                                                              |
| [AltStore/Core/Model/StoreApp.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Model/StoreApp.swift)                                                                                                                                 | `ALTDeviceType`, `Team`                                                                                                                                                                                                                                                                            |
| [AltStore/Core/Model/Team.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Model/Team.swift)                                                                                                                                         | `ALTTeam`, `ALTTeamType`, `Account`, `AppID`, `Team`                                                                                                                                                                                                                                               |
| [AltStore/Core/Model/WidgetDataManager+CoreData.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Model/WidgetDataManager%2BCoreData.swift)                                                                                           | `ALTApplication`                                                                                                                                                                                                                                                                                   |
| [AltStore/Core/Protocols/ALTAppPermission.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Protocols/ALTAppPermission.swift)                                                                                                         | `ALTEntitlement`, `Entitlement`                                                                                                                                                                                                                                                                    |
| [AltStore/Core/Protocols/AppProtocol.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Protocols/AppProtocol.swift)                                                                                                                   | `ALTApplication`                                                                                                                                                                                                                                                                                   |
| [AltStore/LaunchViewController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/LaunchViewController.swift)                                                                                                                               | `Error`                                                                                                                                                                                                                                                                                            |
| [AltStore/Managing Apps/AppExtensionView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Managing%20Apps/AppExtensionView.swift)                                                                                                         | `ALTApplication`                                                                                                                                                                                                                                                                                   |
| [AltStore/Managing Apps/AppManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Managing%20Apps/AppManager.swift)                                                                                                                     | `Archive`, `Error`, `InfoPlistParser`, `Reader`                                                                                                                                                                                                                                                    |
| [AltStore/My Apps/MyAppsViewController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/My%20Apps/MyAppsViewController.swift)                                                                                                             | `ALTProvisioningProfile`, `ALTTeam`, `Error`, `Team`, `zipDirectory`                                                                                                                                                                                                                               |
| [AltStore/Permissions/ReviewPermissionsViewController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Permissions/ReviewPermissionsViewController.swift)                                                                                 | `ALTEntitlement`, `Error`                                                                                                                                                                                                                                                                          |
| [AltStore/Settings/AltAppIconsViewController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Settings/AltAppIconsViewController.swift)                                                                                                   | Import; use may be through inferred member context                                                                                                                                                                                                                                                 |
| [AltStore/Settings/AnisetteServerList.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Settings/AnisetteServerList.swift)                                                                                                                 | `Anisette`, `AnisetteServerData`, `AnisetteServerItem`, `Error`, `ODAValue`                                                                                                                                                                                                                        |
| [AltStore/Settings/SettingsViewController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Settings/SettingsViewController.swift)                                                                                                         | `ALTTeam`, `AltSign`, `Anisette`, `Error`, `Team`, `URLs`, `setLogging`                                                                                                                                                                                                                            |
| [Shared/Extensions/ALTApplication+AltStoreApp.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/Shared/Extensions/ALTApplication%2BAltStoreApp.swift)                                                                                               | `ALTApplication`                                                                                                                                                                                                                                                                                   |
| [SideStore/AppConstants.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/AppConstants.swift)                                                                                                                                             | `ALTFeature`, `Account`, `Anisette`, `AppleAuth`, `Constants`, `DeveloperPortalResultCodes`, `DeveloperServices`, `GrandSlam`, `GrandSlamAuthErrorCodes`, `HTTPStatusCodes`, `Headers`, `Libraries`, `UIDeviceFamilyCodes`, `URLs`                                                                 |
| [SideStore/Core/Anisette/AnisetteConfigManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Anisette/AnisetteConfigManager.swift)                                                                                               | `Anisette`                                                                                                                                                                                                                                                                                         |
| [SideStore/Core/Anisette/AnisetteProvider.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Anisette/AnisetteProvider.swift)                                                                                                         | `ALTAnisetteData`, `Anisette`, `AnisetteDataManager`, `AnisetteError`, `Device`                                                                                                                                                                                                                    |
| [SideStore/Core/Anisette/OnDeviceAnisetteManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Anisette/OnDeviceAnisetteManager.swift)                                                                                           | `ALTAnisetteData`, `Anisette`, `AnisetteData`, `AnisetteDataManager`, `AnisetteMode`                                                                                                                                                                                                               |
| [SideStore/Core/Auth/AuthManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Auth/AuthManager.swift)                                                                                                                           | `ALTAccount`, `ALTAnisetteData`, `ALTAppleAPISession`, `ALTTeam`, `Anisette`, `AnisetteDataManager`, `DeveloperPortal`                                                                                                                                                                             |
| [SideStore/Core/Auth/DeveloperPortalProxy.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Auth/DeveloperPortalProxy.swift)                                                                                                         | `ALTAccount`, `ALTAnisetteData`, `ALTAppGroup`, `ALTAppID`, `ALTAppleAPI`, `ALTAppleAPISession`, `ALTCertificate`, `ALTDevice`, `ALTDeviceType`, `ALTListedProvisioningProfile`, `ALTProfileType`, `ALTProvisioningProfile`, `ALTTeam`, `ALTX509Certificate`, `CertificateType`, `DeveloperPortal` |
| [SideStore/Core/Auth/Flows/CertificateProvisioningFlow.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Auth/Flows/CertificateProvisioningFlow.swift)                                                                               | `ALTCertificate`, `ALTTeam`, `ALTTeamType`, `ALTX509Certificate`, `Error`, `Team`                                                                                                                                                                                                                  |
| [SideStore/Core/Auth/Flows/CodeSignValidationFlow.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Auth/Flows/CodeSignValidationFlow.swift)                                                                                         | `ALTApplication`, `ALTCertificate`, `ALTTeam`, `ALTX509Certificate`, `Error`                                                                                                                                                                                                                       |
| [SideStore/Core/Auth/Flows/DeviceRegistrationFlow.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Auth/Flows/DeviceRegistrationFlow.swift)                                                                                         | `ALTDevice`, `ALTTeam`, `Device`, `Error`                                                                                                                                                                                                                                                          |
| [SideStore/Core/Auth/SideSignConfigManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Auth/SideSignConfigManager.swift)                                                                                                       | `DeveloperPortal`, `SideSignHeaders`                                                                                                                                                                                                                                                               |
| [SideStore/Core/Certificates/CertificateASN1Parser.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Certificates/CertificateASN1Parser.swift)                                                                                       | Import; use may be through inferred member context                                                                                                                                                                                                                                                 |
| [SideStore/Core/Certificates/CertificateManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Certificates/CertificateManager.swift)                                                                                             | `ALTApplication`, `ALTCertificate`, `ALTX509Certificate`, `isPKCS12`                                                                                                                                                                                                                               |
| [SideStore/Core/Certificates/CertificateStore.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Certificates/CertificateStore.swift)                                                                                                 | `ALTCertificate`                                                                                                                                                                                                                                                                                   |
| [SideStore/Core/Certificates/CodeSignValidator.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Certificates/CodeSignValidator.swift)                                                                                               | `ALTProvisioningProfile`, `ALTTeam`, `ALTX509Certificate`, `Account`, `Error`, `Signer`, `Team`                                                                                                                                                                                                    |
| [SideStore/Core/Certificates/OCSPValidator.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Certificates/OCSPValidator.swift)                                                                                                       | `ALTCertificate`, `ALTX509Certificate`, `Error`                                                                                                                                                                                                                                                    |
| [SideStore/Core/Operations/Errors/VerificationError.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/Errors/VerificationError.swift)                                                                                     | `ALTApplication`, `Device`, `Entitlement`, `Error`                                                                                                                                                                                                                                                 |
| [SideStore/Core/Operations/OperationContexts.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/OperationContexts.swift)                                                                                                   | `ALTAppGroup`, `ALTAppID`, `ALTApplication`, `ALTCertificate`, `ALTEntitlement`, `ALTProvisioningProfile`, `Error`                                                                                                                                                                                 |
| [SideStore/Core/Operations/OperationEntitlements.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/OperationEntitlements.swift)                                                                                           | `ALTEntitlement`                                                                                                                                                                                                                                                                                   |
| [SideStore/Core/Operations/PipelineExecutionHandler.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineExecutionHandler.swift)                                                                                     | `ALTApplication`, `ALTEntitlement`, `ALTProvisioningProfile`, `ALTTeamType`                                                                                                                                                                                                                        |
| [SideStore/Core/Operations/PipelineExecutor.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineExecutor.swift)                                                                                                     | `ALTApplication`, `Error`                                                                                                                                                                                                                                                                          |
| [SideStore/Core/Operations/PipelineOperations/CacheResignedMetadataOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/CacheResignedMetadataOperation.swift)                                   | `ALTApplication`, `InfoPlistParser`                                                                                                                                                                                                                                                                |
| [SideStore/Core/Operations/PipelineOperations/CacheSigningCertOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/CacheSigningCertOperation.swift)                                             | Import; use may be through inferred member context                                                                                                                                                                                                                                                 |
| [SideStore/Core/Operations/PipelineOperations/ChangeAppIconOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/ChangeAppIconOperation.swift)                                                   | `InfoPlistParser`                                                                                                                                                                                                                                                                                  |
| [SideStore/Core/Operations/PipelineOperations/CreateIpaOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/CreateIpaOperation.swift)                                                           | `zipAppBundle`                                                                                                                                                                                                                                                                                     |
| [SideStore/Core/Operations/PipelineOperations/EmbedSigningCertOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/EmbedSigningCertOperation.swift)                                             | `ALTCertificate`                                                                                                                                                                                                                                                                                   |
| [SideStore/Core/Operations/PipelineOperations/ExportResignedIpaOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/ExportResignedIpaOperation.swift)                                           | Import; use may be through inferred member context                                                                                                                                                                                                                                                 |
| [SideStore/Core/Operations/PipelineOperations/FetchProvisioningProfilesOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/FetchProvisioningProfilesOperation.swift)                           | `ALTAppGroup`, `ALTAppID`, `ALTApplication`, `ALTEntitlement`, `ALTFeature`, `ALTProvisioningProfile`, `ALTTeam`, `Error`, `Team`                                                                                                                                                                  |
| [SideStore/Core/Operations/PipelineOperations/InstallAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/InstallAppOperation.swift)                                                         | `ALTApplication`, `ALTCertificate`, `ALTProvisioningProfile`, `ALTTeam`, `Team`                                                                                                                                                                                                                    |
| [SideStore/Core/Operations/PipelineOperations/PatchInfoPlistOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/PatchInfoPlistOperation.swift)                                                 | `ALTApplication`, `ALTEntitlement`, `Error`, `InfoPlistParser`                                                                                                                                                                                                                                     |
| [SideStore/Core/Operations/PipelineOperations/PerformBackupRestoreOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/PerformBackupRestoreOperation.swift)                                     | `Error`, `URLs`                                                                                                                                                                                                                                                                                    |
| [SideStore/Core/Operations/PipelineOperations/PreflightChecksOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/PreflightChecksOperation.swift)                                               | `ALTApplication`                                                                                                                                                                                                                                                                                   |
| [SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift)                                                         | `ALTApplication`, `ALTProvisioningProfile`                                                                                                                                                                                                                                                         |
| [SideStore/Core/Operations/PipelineOperations/RemoveAppExtensionsOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/RemoveAppExtensionsOperation.swift)                                       | `ALTApplication`                                                                                                                                                                                                                                                                                   |
| [SideStore/Core/Operations/PipelineOperations/ResignAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/ResignAppOperation.swift)                                                           | `ALTApplication`, `ALTCertificate`, `ALTProvisioningProfile`, `ALTSigner`, `ALTTeam`, `InfoPlistParser`, `signApp`                                                                                                                                                                                 |
| [SideStore/Core/Operations/PipelineOperations/SendAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/SendAppOperation.swift)                                                               | `ALTApplication`                                                                                                                                                                                                                                                                                   |
| [SideStore/Core/Operations/PipelineOperations/StageAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/StageAppOperation.swift)                                                             | `ALTApplication`                                                                                                                                                                                                                                                                                   |
| [SideStore/Core/Operations/PipelineOperations/StageBackupAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/StageBackupAppOperation.swift)                                                 | `ALTApplication`, `Error`, `unzipAppBundle`                                                                                                                                                                                                                                                        |
| [SideStore/Core/Operations/PipelineOperations/UpdateAppCertificateOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/UpdateAppCertificateOperation.swift)                                     | Import; use may be through inferred member context                                                                                                                                                                                                                                                 |
| [SideStore/Core/Operations/PipelineOperations/UserCustomizationOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/UserCustomizationOperation.swift)                                           | `ALTEntitlement`, `InfoPlistParser`                                                                                                                                                                                                                                                                |
| [SideStore/Core/Operations/PipelineOperations/VerifyAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/VerifyAppOperation.swift)                                                           | `ALTApplication`, `ALTEntitlement`                                                                                                                                                                                                                                                                 |
| [SideStore/Core/Operations/PipelineOperations/VerifyCertificateOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/VerifyCertificateOperation.swift)                                           | `ALTTeam`, `ALTX509Certificate`, `Team`                                                                                                                                                                                                                                                            |
| [SideStore/Core/Operations/PipelineRunner.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineRunner.swift)                                                                                                         | `ALTApplication`, `ALTEntitlement`, `Error`                                                                                                                                                                                                                                                        |
| [SideStore/Core/Operations/RefreshGroup.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/RefreshGroup.swift)                                                                                                             | `Error`                                                                                                                                                                                                                                                                                            |
| [SideStore/Core/Operations/StandaloneExecutionHandler.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneExecutionHandler.swift)                                                                                 | `ALTAccount`, `ALTAppleAPISession`, `ALTTeam`, `ALTTeamType`, `ALTX509Certificate`, `AccountRepairDecision`, `Error`, `TwoFactorRequest`, `TwoFactorResponse`                                                                                                                                      |
| [SideStore/Core/Operations/StandaloneOperations/DeactivateAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/DeactivateAppOperation.swift)                                               | Import; use may be through inferred member context                                                                                                                                                                                                                                                 |
| [SideStore/Core/Operations/StandaloneOperations/DownloadAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/DownloadAppOperation.swift)                                                   | `ALTApplication`, `Error`, `unzipAppBundle`                                                                                                                                                                                                                                                        |
| [SideStore/Core/Operations/StandaloneOperations/InjectBatchProfilesOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/InjectBatchProfilesOperation.swift)                                   | Import; use may be through inferred member context                                                                                                                                                                                                                                                 |
| [SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift)                                                             | `ALTAccount`, `ALTAnisetteData`, `ALTAppleAPISession`, `ALTCertificate`, `ALTTeam`, `Account`, `DeveloperPortalError`, `Device`, `Error`, `Team`                                                                                                                                                   |
| [SideStore/Core/Operations/StandaloneOperations/SyncAppIDsOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/SyncAppIDsOperation.swift)                                                     | `ALTAppID`, `ALTTeam`, `AppID`, `Team`                                                                                                                                                                                                                                                             |
| [SideStore/Core/Profiles/ProfileManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Profiles/ProfileManager.swift)                                                                                                             | `ALTCertificate`, `ALTProvisioningProfile`, `ALTX509Certificate`                                                                                                                                                                                                                                   |
| [SideStore/Handlers/PipelineHandler.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Handlers/PipelineHandler.swift)                                                                                                                     | `ALTApplication`, `ALTEntitlement`, `ALTTeamType`, `AppID`, `InfoPlistParser`, `Team`                                                                                                                                                                                                              |
| [SideStore/Handlers/SignInFlowHandler.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Handlers/SignInFlowHandler.swift)                                                                                                                 | `ALTAccount`, `ALTAppleAPISession`, `ALTTeam`, `ALTTeamType`, `ALTX509Certificate`, `Account`, `AccountRepairDecision`, `Device`, `Error`, `TrustedPhoneNumber`, `TwoFactorDeliveryMode`, `TwoFactorRequest`, `TwoFactorResponse`, `URLs`                                                          |
| [SideStore/MaintenanceManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/MaintenanceManager.swift)                                                                                                                                 | `AnisetteDataManager`                                                                                                                                                                                                                                                                              |
| [SideStore/Utils/common/ArchiveFingerprint.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Utils/common/ArchiveFingerprint.swift)                                                                                                       | `Archive`, `Entry`, `Reader`                                                                                                                                                                                                                                                                       |
| [SideStore/Utils/importexport/ImportExport.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Utils/importexport/ImportExport.swift)                                                                                                       | `Account`, `Error`, `unzipArchive`                                                                                                                                                                                                                                                                 |
| [SideStore/Views/Components/AppInfoView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Components/AppInfoView.swift)                                                                                                             | `ALTProvisioningProfile`, `Device`, `InfoPlistParser`, `Team`                                                                                                                                                                                                                                      |
| [SideStore/Views/Components/BundleResourceBrowserView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Components/BundleResourceBrowserView.swift)                                                                                 | `ALTProvisioningProfile`, `InfoPlistParser`, `unzipAppBundle`                                                                                                                                                                                                                                      |
| [SideStore/Views/Components/CodeResourcesViewer.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Components/CodeResourcesViewer.swift)                                                                                             | `Error`                                                                                                                                                                                                                                                                                            |
| [SideStore/Views/Components/CustomAppIDAlertViewController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Components/CustomAppIDAlertViewController.swift)                                                                       | `InfoPlistParser`, `Team`                                                                                                                                                                                                                                                                          |
| [SideStore/Views/Components/EntitlementsCustomizationCoreView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Components/EntitlementsCustomizationCoreView.swift)                                                                 | `ALTTeamType`, `Account`, `Entitlement`, `EntitlementValueType`                                                                                                                                                                                                                                    |
| [SideStore/Views/Components/EntitlementsCustomizationSheetView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Components/EntitlementsCustomizationSheetView.swift)                                                               | `ALTTeamType`                                                                                                                                                                                                                                                                                      |
| [SideStore/Views/Components/EntitlementsCustomizationView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Components/EntitlementsCustomizationView.swift)                                                                         | `ALTTeamType`                                                                                                                                                                                                                                                                                      |
| [SideStore/Views/Components/EntitlementsCustomizationViewModel.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Components/EntitlementsCustomizationViewModel.swift)                                                               | `ALTTeamType`, `Entitlement`, `EntitlementValueType`                                                                                                                                                                                                                                               |
| [SideStore/Views/Components/InfoPlistContainerView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Components/InfoPlistContainerView.swift)                                                                                       | `InfoPlistParser`                                                                                                                                                                                                                                                                                  |
| [SideStore/Views/Components/InfoPlistCustomizationCoreView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Components/InfoPlistCustomizationCoreView.swift)                                                                       | `InfoPlistParser`, `Team`                                                                                                                                                                                                                                                                          |
| [SideStore/Views/Components/MachOResourceViewer.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Components/MachOResourceViewer.swift)                                                                                             | `Entry`, `Libraries`, `Team`                                                                                                                                                                                                                                                                       |
| [SideStore/Views/Components/SuffixEnforcedTextField.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Components/SuffixEnforcedTextField.swift)                                                                                     | `InfoPlistParser`                                                                                                                                                                                                                                                                                  |
| [SideStore/Views/Settings/Advanced/CacheMgmt/CacheViewModel.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/CacheMgmt/CacheViewModel.swift)                                                                     | `ALTApplication`                                                                                                                                                                                                                                                                                   |
| [SideStore/Views/Settings/Advanced/Certificates/ActiveCertSectionView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Certificates/ActiveCertSectionView.swift)                                                 | Import; use may be through inferred member context                                                                                                                                                                                                                                                 |
| [SideStore/Views/Settings/Advanced/Certificates/CertificateDetailView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Certificates/CertificateDetailView.swift)                                                 | `ALTCertificate`, `ALTX509Certificate`                                                                                                                                                                                                                                                             |
| [SideStore/Views/Settings/Advanced/Certificates/CertificateExporter.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Certificates/CertificateExporter.swift)                                                     | `ALTCertificate`, `ALTX509Certificate`                                                                                                                                                                                                                                                             |
| [SideStore/Views/Settings/Advanced/Certificates/CertificateRowView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Certificates/CertificateRowView.swift)                                                       | `ALTX509Certificate`                                                                                                                                                                                                                                                                               |
| [SideStore/Views/Settings/Advanced/Certificates/CertificateTypes.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Certificates/CertificateTypes.swift)                                                           | `ALTX509Certificate`                                                                                                                                                                                                                                                                               |
| [SideStore/Views/Settings/Advanced/Certificates/CertificatesListView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Certificates/CertificatesListView.swift)                                                   | `ALTX509Certificate`                                                                                                                                                                                                                                                                               |
| [SideStore/Views/Settings/Advanced/Certificates/CertificatesView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Certificates/CertificatesView.swift)                                                           | `ALTX509Certificate`, `CertificateType`, `Error`                                                                                                                                                                                                                                                   |
| [SideStore/Views/Settings/Advanced/Certificates/CertificatesViewModel.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Certificates/CertificatesViewModel.swift)                                                 | `ALTAppleAPISession`, `ALTCertificate`, `ALTCertificateError`, `ALTTeam`, `ALTX509Certificate`, `CertificateType`, `isPKCS12`                                                                                                                                                                      |
| [SideStore/Views/Settings/Advanced/Certificates/PrivateKeyTextInputView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Certificates/PrivateKeyTextInputView.swift)                                             | `ALTCertificate`, `ALTX509Certificate`                                                                                                                                                                                                                                                             |
| [SideStore/Views/Settings/Advanced/Certificates/SetCertificateAlertViewController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Certificates/SetCertificateAlertViewController.swift)                         | `ALTX509Certificate`                                                                                                                                                                                                                                                                               |
| [SideStore/Views/Settings/Advanced/Certificates/SignableCertificatesListViewController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Certificates/SignableCertificatesListViewController.swift)               | `ALTCertificate`                                                                                                                                                                                                                                                                                   |
| [SideStore/Views/Settings/Advanced/DeveloperServices/AppGroups/AppGroupsListView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/DeveloperServices/AppGroups/AppGroupsListView.swift)                           | `ALTAppGroup`                                                                                                                                                                                                                                                                                      |
| [SideStore/Views/Settings/Advanced/DeveloperServices/AppIDs/AppIDDetailView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/DeveloperServices/AppIDs/AppIDDetailView.swift)                                     | `ALTAppID`, `Feature`                                                                                                                                                                                                                                                                              |
| [SideStore/Views/Settings/Advanced/DeveloperServices/AppIDs/AppIDsListView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/DeveloperServices/AppIDs/AppIDsListView.swift)                                       | `ALTAppID`                                                                                                                                                                                                                                                                                         |
| [SideStore/Views/Settings/Advanced/DeveloperServices/Certificates/CertificatePortalDetailView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/DeveloperServices/Certificates/CertificatePortalDetailView.swift) | `ALTX509Certificate`, `Team`                                                                                                                                                                                                                                                                       |
| [SideStore/Views/Settings/Advanced/DeveloperServices/Certificates/CertificatesPortalListView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/DeveloperServices/Certificates/CertificatesPortalListView.swift)   | `ALTX509Certificate`                                                                                                                                                                                                                                                                               |
| [SideStore/Views/Settings/Advanced/DeveloperServices/DeveloperServicesView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/DeveloperServices/DeveloperServicesView.swift)                                       | `Account`, `Error`, `Team`                                                                                                                                                                                                                                                                         |
| [SideStore/Views/Settings/Advanced/DeveloperServices/DeveloperServicesViewModel.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/DeveloperServices/DeveloperServicesViewModel.swift)                             | `ALTAppGroup`, `ALTAppID`, `ALTDevice`, `ALTDeviceType`, `ALTListedProvisioningProfile`, `ALTProfileType`, `ALTProvisioningProfile`, `ALTTeam`, `ALTX509Certificate`, `DeveloperServices`, `Device`                                                                                                |
| [SideStore/Views/Settings/Advanced/DeveloperServices/Devices/DevicesListView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/DeveloperServices/Devices/DevicesListView.swift)                                   | `ALTDevice`, `ALTDeviceType`, `Device`                                                                                                                                                                                                                                                             |
| [SideStore/Views/Settings/Advanced/DeveloperServices/Profiles/CreateManualProfileView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/DeveloperServices/Profiles/CreateManualProfileView.swift)                 | `ALTAppID`, `ALTDevice`, `ALTProfileType`                                                                                                                                                                                                                                                          |
| [SideStore/Views/Settings/Advanced/DeveloperServices/Profiles/ProfilePortalDetailView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/DeveloperServices/Profiles/ProfilePortalDetailView.swift)                 | `ALTListedProvisioningProfile`, `Device`, `Team`                                                                                                                                                                                                                                                   |
| [SideStore/Views/Settings/Advanced/DeveloperServices/Profiles/ProfilesListView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/DeveloperServices/Profiles/ProfilesListView.swift)                               | `ALTListedProvisioningProfile`                                                                                                                                                                                                                                                                     |
| [SideStore/Views/Settings/Advanced/Profiles/ProfileManagementView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Profiles/ProfileManagementView.swift)                                                         | `ALTCertificate`, `ALTListedProvisioningProfile`, `ALTProvisioningProfile`, `Error`, `Signer`                                                                                                                                                                                                      |
| [SideStore/Views/Settings/Advanced/Profiles/ProfileManagementViewModel.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Profiles/ProfileManagementViewModel.swift)                                               | `ALTListedProvisioningProfile`, `ALTProvisioningProfile`, `ALTTeam`                                                                                                                                                                                                                                |
| [SideStore/Views/Settings/Advanced/Profiles/SelectProfileViewController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Profiles/SelectProfileViewController.swift)                                             | `ALTCertificate`, `ALTProvisioningProfile`                                                                                                                                                                                                                                                         |
| [SideStore/Views/Settings/Advanced/Profiles/SetProfileAlertViewController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Profiles/SetProfileAlertViewController.swift)                                         | `ALTCertificate`, `ALTProvisioningProfile`, `Signer`, `Team`                                                                                                                                                                                                                                       |
| [SideStore/Views/Settings/Advanced/UserCustomizations/SideSign/SideSignConfigurationView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/UserCustomizations/SideSign/SideSignConfigurationView.swift)           | `AppleAuth`, `Constants`, `DeveloperServices`, `Error`, `GrandSlam`, `SideSignHeaders`                                                                                                                                                                                                             |
| [SideStore/Views/Settings/Auth/AccountVerificationRow.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Auth/AccountVerificationRow.swift)                                                                                 | `ALTTeam`, `Account`, `Device`                                                                                                                                                                                                                                                                     |
| [SideStore/Views/Settings/Auth/RevokeCertificatesAlertViewController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Auth/RevokeCertificatesAlertViewController.swift)                                                   | `ALTTeamType`, `ALTX509Certificate`                                                                                                                                                                                                                                                                |
| [SideStore/Views/Settings/Diagnostics/DeveloperOptionsView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Diagnostics/DeveloperOptionsView.swift)                                                                       | `Account`, `Device`, `SideSignLogging`, `setLogging`                                                                                                                                                                                                                                               |

## 28. Final validation record

- **Technical coverage:** all 21 requested library topics, both integration directions, configuration, dependencies,
  CLI separation, responsibility matrix, minimal subset and future runtime cases are documented. Delegated algorithm/
  native correctness and device/service behavior remain explicitly unverified rather than silently assumed.
- **Source navigation:** 131 primary path entries in 75 evidence groups, with 289 indexed symbol tokens checked in
  their cited files. All 44 library Swift source files are represented. The separate consumer inventory records all
  127 explicit SideSign import sites; it is a textual navigation aid, while section 22 supplies the traced contracts.
- **Links:** relative document files/fragments and evidence anchors pass local checks. Known pinned GitHub source
  permalink paths were checked against the corresponding local trees; no live HTTP availability claim is needed to
  establish that the recorded source file exists at the audited pin.
- **Diagrams:** ten Mermaid diagrams cover all required subjects. Fence/type/bracket and sequence-participant checks
  passed, and node/edge, control-block and participant syntax received manual review. No Mermaid CLI/parser/renderer
  was installed in the available environment; renderer execution was not possible and no dependency was installed.
- **Reference integrity:** all 22 reference repository/worktree HEAD, clean-status and recursive-gitlink snapshots
  exactly match the audit baseline, including official SideStore and detached SideSign. No source, pin or remote
  changed.
- **Git isolation:** byStore remains on dev at 2a0a5b7abd6be07e53ae70923a50a1b0ded2a264. Only REF.md, SIDESTORE.md and
  this new SIDESIGN.md are documentation changes. The pre-existing untracked .idea directory was preserved.
  No changes are staged, no ref files are tracked/staged, /ref/ remains ignored and docs/ref remains trackable.
- **Execution limits:** no application build, test suite, package resolution/indexing, dependency installation,
  credential signing/export, Apple authentication, certificate/profile mutation or device action was executed.
  No commit or push occurred.

The remaining assurance gates are the specific dependency/runtime cases in sections 21, 23 and 26.
The original SideSign task created no byStore implementation, dependency-specific document or byServer change.
The subsequent [CodeSignKit follow-up](CODESIGNKIT.md) adds its dedicated source audit and the targeted clarifications
above; it does not change the SideSign/SideStore pins, application implementation or profile-only refresh contract.

