# AnisetteKit: source architecture, integration, and security audit

**Audit date:** 2026-11-05 (Europe/Lisbon)
**Evidence labels:** **Confirmed** = directly supported by inspected pinned source; **Inferred** = source-supported
interpretation; **Not found** = targeted search did not locate the behavior; **Unresolved** = source is insufficient;
**Proposed** = recommendation for byStore. **Scope:** static source review only. No builds, tests, Apple authentication,
HTTP requests, account access, device operations, or reference checkout changes were performed.

## 1. Executive summary

**Confirmed:** At this pin AnisetteKit combines (1) a public request-header/data API, (2) a provider abstraction with
built-in local ADI execution providers, and (3) an Apple provisioning HTTP client used when a reusable ADI provisioning
blob is absent. It is not merely a header model, and it is not by itself a general remote-Anisette-server client. A
custom provider can delegate the ADI start/end operations elsewhere; SideSign supplies such a remote-server adapter. The
default providers instead require local ADI shared libraries and execute their interfaces through native macOS loading
or Unicorn-backed emulation.

The normal high-level flow may contact Apple’s GSA lookup and provisioning URLs to provision or renew an ADI blob. “No
external Anisette server” in the README therefore does not mean “no network.” An existing disk blob is reused based on
file existence, without a freshness check in this layer; each call still asks its provider for the OTP and machine ID.

AnisetteKit does not authenticate an Apple account, run SRP, handle 2FA, create a Developer Portal session, or obtain
certificates. SideSign owns those higher-level authentication operations and consumes Anisette data. SideSign
independently depends on GSACryptoKit for GSA cryptography. SideStore’s app-level provider choice, Keychain handling,
and UI are separate responsibilities again.

**Proposed for byStore:** keep Anisette acquisition behind a narrow provider interface; select either local ADI or an
explicitly configured remote provider as a product/security decision. Reuse AnisetteKit only if its
local-provider/native-library and AGPL/build constraints are acceptable and verified. Do not equate valid-looking
headers with fresh data or successful Apple authentication.

## 2. Scope and methodology

The review follows the required research order: check repository/ref integrity; inspect manifest and all AnisetteKit
sources/tests; trace the consumer path through SideSign and SideStore; compare AltSideStore; review transport,
persistence, parsing, error, logging, and concurrency behavior; then make explicitly proposed byStore recommendations.
The existing ecosystem notes read before the trace were docs/REF.md, SIDESTORE.md, SIDESIGN.md, CODESIGNKIT.md,
MINIMUXER.md, IDEVICE.md, and REMOTEPAIRINGKIT.md. Relevant prior claims were checked against the pinned source; the
material correction is recorded in §37.

Evidence is limited to source and package metadata at the revisions in §3. The repository README describes intended use
but is not treated as proof when it conflicts with the manifest or implementation. Absence claims mean a targeted search
of the named pinned source, not proof about other revisions, servers, or shipped binaries. Runtime semantics that depend
on Apple or remote-server behavior remain unverified. The cross-document correction is recorded in §37.

## 3. Source revisions and integrity

| Checkout                        | Expected and observed revision                | Status                                                        |
|---------------------------------|-----------------------------------------------|---------------------------------------------------------------|
| byStore working repository      | dev, f72b546017dde0efb590031125c01a0444bce7ec | HEAD unchanged; first-pass audit documents were present and unstaged at second-pass start |
| ref/sources/AnisetteKit         | db8b41022697b6c19be8a5f01a1ce834145a2a26      | Match                                                         |
| ref/sources/GSACryptoKit        | eae2590eaf17fe98ce9c76b3ec2bd42b780eb123      | Match                                                         |
| ref/sources/unicorn             | a53ddc9ac6d65b24936d4a37917333fcd816cfd0      | Match                                                         |
| ref/SideStore                   | cd260851ae99bf1fc946b123db24e89c8cd21dc6      | Match                                                         |
| SideStore SideSign submodule    | 752d1ef602aa792a432ffa1e71646dc1ecf7363c      | Match                                                         |
| ref/AltSideStore                | b71105e804ee3184ed840be27d7664a327cb989e      | Match                                                         |
| AltSideStore SideSign submodule | 752d1ef602aa792a432ffa1e71646dc1ecf7363c      | Match                                                         |
| SideStore Minimuxer submodule   | 12be70dc2627307a16bfd2dc7a009080d5bec909      | Match                                                         |

Reference checkouts were clean at inspection and remained read-only. /ref/ is ignored. The final integrity check is
recorded in the completion report, not assumed from this table.

## 4. Repository architecture

The repository has one Swift package product, three source/test target definitions, and a conditional Darwin Unicorn
binary target. The app-facing Swift sources are under Sources; the C++/C ABI and ELF/Unicorn loader are under Native;
the sole test target is under Tests. No resource or example directory, or bundled ADI .so libraries, appears in the
pinned checkout. The code expects callers to provide the native library directory. On Darwin, the native target declares
a Unicorn XCFramework URL plus checksum; elsewhere the manifest links a system library named unicorn.

The manifest declares iOS 15 and macOS 12, Swift tools 6.0, and C++17. On macOS, the default provider is Native; on the
declared iOS target, the default provider is Unicorn. The Darwin manifest still includes the Unicorn target in
`anisette_core` for either selection, including an injected remote provider. The README also names tvOS and visionOS,
but those platforms are absent from the manifest deployment list. The declared source/build contract and README claims
are not a verified build matrix.

~~~mermaid
flowchart TB
    P[AnisetteKit Swift package] --> API[Sources: client models DTO errors constants logging]
    P --> CORE[Native target: anisette_core]
    P --> TEST[Test target: AnisetteKitTests]
    CORE --> MAC[macOS native loader and ADI bridge]
    CORE --> UC[Unicorn emulation bridge]
    MAC --> SO[Caller supplied ADI shared libraries]
    UC --> SO
    CORE --> UNICORN[Darwin Unicorn XCFramework or non-Darwin system unicorn]
    API --> APPLE[Apple GSA provisioning HTTP endpoints when provisioning is needed]
    API --> PROVIDER[AnisetteDataProvider abstraction]
    PROVIDER --> MAC
    PROVIDER --> UC
    PROVIDER -. custom adapter .-> REMOTE[Optional provider implementation outside this package]
~~~

The README calls the package on-device and serverless. That describes its default local provider strategy, not every
request: runProvisioningFlow uses URLSession.shared with Apple-supplied provisioning endpoints. The manifest and local
file list also do not establish the provenance/content of the downloaded native ADI libraries.

## 5. Package and dependency graph

The package graph is intentionally small at SwiftPM level:

~~~mermaid
flowchart LR
    SIDE[SideStore app source] --> SS[SideSign package]
    SS --> AK[AnisetteKit package]
    SS --> GSA[GSACryptoKit package]
    AK --> CORE[anisette_core C++ target]
    CORE --> U[Unicorn artifact on Darwin]
    CORE --> SYS[libunicorn linker name otherwise]
    AK -.->|requires caller-supplied ADI libraries| ADI[libstoreservicescore.so and libCoreADI.so]
    SS --> RA[SideSign RemoteAnisetteDataProvider]
    RA -. conforms to .-> PROTO[AnisetteDataProvider]
    RA --> SERVER[Configured remote Anisette server]
~~~

AnisetteKit’s Package.swift declares no package dependencies. SideSign declares AnisetteKit and GSACryptoKit as separate
package dependencies/products; Package.resolved pins each in SideSign’s graph. AnisetteKit does not import GSACryptoKit.
The app imports AnisetteKit directly in its on-device/config managers while the module is supplied through the SideSign
package graph in the inspected project setup. SideSign’s Authentication.swift imports GSACryptoKit and performs
account-authentication cryptographic work.

The Darwin Unicorn release URL and checksum are declared, but this checkout contains no downloaded release archive.
Source checkout, package resolution, binary identity/provenance, build compatibility, and runtime compatibility are
separate evidence levels; only the first two are established here.

## 6. Public API inventory

The rows describe the pinned public surface, not a claim that SideStore uses every API. Paths below link directly to the
inspected checkout and line anchors.

| Public symbol / file                                                                                                                                                                                                | Signature or responsibility                                                                                                                                                                               | State, error, network, lifecycle notes                                                                                                                                                                                                                                        | Consumer status                                                                                                                         |
|---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------|
| ProvisioningStorage, AnisetteClientProtocol, LibraryDirectoryResolver, AnisetteClient — [AnisetteClient.swift](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L15-L119)                                 | disk / memory(existingBlob:); async getAnisetteData(UUID, storage, headers) -> (headers, newBlob); resolver @Sendable () throws -> URL; AnisetteClient.init, validateLibrariesExist, and getAnisetteData  | Throws provider, file, plist, and typed errors; default provider varies by OS; init requires resolver and file presence for built-in local providers. Network only arises on a provisioning miss in the built-in client path.                                                 | Core public interface; SideStore uses through SideSign and its own managers.                                                            |
| Internal client flow — [AnisetteClient.swift](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L121-L390)                                                                                                 | routing cache, blob resolver, provisioning sequence, request construction, Apple plist parsing                                                                                                            | Private/internal implementation; runProvisioningFlow is not public. No injected URLSession or cancellation-specific API.                                                                                                                                                      | Not directly callable by downstream clients.                                                                                            |
| AnisetteDataProvider, CStringPointer, UnicornAnisetteDataProvider, conditional NativeAnisetteDataProvider — [AnisetteDataProvider.swift](../../ref/sources/AnisetteKit/Sources/AnisetteDataProvider.swift#L11-L128) | requiresLocalLibraries; getAnisetteHeaders; startProvision; endProvision; built-in provider wrappers around C functions                                                                                   | Protocol requirements are async throws; built-in concrete methods implement synchronously and throw. Input identifiers are [UInt8]; public low-level APIs do not validate identifier length before the C ABI expects UUID bytes. Built-ins require caller-supplied libraries. | SideSign’s remote adapter implements the protocol; local providers are available but SideStore chooses them through its own mode logic. |
| AnisetteRequestHeaders — [AnisetteRequestHeaders.swift](../../ref/sources/AnisetteKit/Sources/AnisetteRequestHeaders.swift#L11-L73)                                                                                 | Optional machineID, OTP, localUserID, routingInfo, deviceID, serialNumber, clientInfo, userAgent, date, clientTime, locale, timeZone, contentType, accept; rawHeaders; init/defaultHeaders/overrides/with | Codable value type; optional values and overrides are not validated for emptiness or format.                                                                                                                                                                                  | Used by SideStore config/SideSign.                                                                                                      |
| AnisetteHeadersDTO — [AnisetteHeadersDTO.swift](../../ref/sources/AnisetteKit/Sources/AnisetteHeadersDTO.swift#L11-L79)                                                                                             | Case-sensitive or case-insensitive dictionary conversion and request-header serialization                                                                                                                 | Converts known Apple header names; imported raw dictionary is retained in rawHeaders, but reserialization is based on known typed fields, so unknown keys are not round-tripped.                                                                                              | Used by the client and SideSign model conversion.                                                                                       |
| AnisetteDataResponse — [AnisetteDataResponse.swift](../../ref/sources/AnisetteKit/Sources/AnisetteDataResponse.swift#L11-L29)                                                                                       | OTP and machineID; initializer from [String:String]                                                                                                                                                       | Requires exact response keys at dictionary initialization; no nonempty check.                                                                                                                                                                                                 | Used by provider implementations.                                                                                                       |
| AnisetteHeaderResponse — [AnisetteHeaderResponse.swift](../../ref/sources/AnisetteKit/Sources/AnisetteHeaderResponse.swift#L11-L19)                                                                                 | Duplicate OTP and machineID value type                                                                                                                                                                    | Separate public declaration; no consumer found in the inspected SideStore/SideSign call path.                                                                                                                                                                                 | Public but unused in the traced path.                                                                                                   |
| AnisetteError — [AnisetteError.swift](../../ref/sources/AnisetteKit/Sources/AnisetteError.swift#L11-L41)                                                                                                            | invalidArgument, loaderFailed, symbolMissing, readFailure, invalidResponse, adiError, librariesNotFound, httpError                                                                                        | Swift constructs only a subset directly; C/native JSON failures and errors have mapping behavior; Foundation and filesystem errors can also escape.                                                                                                                           | Typed failure API.                                                                                                                      |
| AnisetteConstants — [Constants.swift](../../ref/sources/AnisetteKit/Sources/Constants.swift#L11-L55)                                                                                                                | Apple lookup URL; header names/defaults; files; required library names; fixed defaults                                                                                                                    | Source constants are mutable compatibility assumptions, not proof Apple continues to accept values.                                                                                                                                                                           | Used by client and SideSign.                                                                                                            |
| Logging API — [AnisetteKitLogging.swift](../../ref/sources/AnisetteKit/Sources/AnisetteKitLogging.swift#L11-L85)                                                                                                    | isLoggingEnabled, setLogging, debugLog, verboseLog, formatLogMessage                                                                                                                                      | verboseLog is gated; debugLog prints without checking the enabled flag.                                                                                                                                                                                                       | SideSign forwards its logging switch; both public helpers are externally callable.                                                      |
| safeTimeZoneAbbreviation — [AnisetteKit.swift](../../ref/sources/AnisetteKit/Sources/AnisetteKit.swift#L1-L47)                                                                                                      | Public helper to get an abbreviation with fallback                                                                                                                                                        | Pure helper; no network.                                                                                                                                                                                                                                                      | SideSign uses it when building headers.                                                                                                 |

The exact core call contracts are:

- AnisetteClient.init (provisioningDir: URL, clientInfo: String = default, userAgent: String = default, lookupURL: URL =
  default, requiredLibraries: [String] = default, provider: (any AnisetteDataProvider)? = nil, libraryDirectoryResolver:
  LibraryDirectoryResolver? = nil) throws.
- AnisetteClient.validateLibrariesExist (at: URL, requiredLibraries: [String] = default) -> Bool.
- AnisetteClient.getAnisetteData (identifier: UUID, storage: ProvisioningStorage = .disk, headers:
  AnisetteRequestHeaders? = nil) async throws -> (headers: [String: String], newBlob: Data?). The protocol requirement
  takes storage and custom headers; its public extension supplies the defaults.
- AnisetteDataProvider requiresLocalLibraries, getAnisetteHeaders (libDir: String, provisioningDir: String,
  identifier: [UInt8], adiPb: [UInt8]) async throws -> AnisetteDataResponse, startProvision (libDir: String,
  provisioningDir: String, identifier: [UInt8], spim: [UInt8]) async throws -> (cpim: Data, session: UInt32), and
  endProvision (libDir: String, provisioningDir: String, identifier: [UInt8], session: UInt32, ptm: [UInt8],
  tk: [UInt8]) async throws -> Data. Built-in structs satisfy these requirements with synchronous throwing
  implementations.
- AnisetteHeadersDTO exposes dictionary and isCaseSensitive, initializer overloads for a dictionary or
  AnisetteRequestHeaders, headers conversion, and static toDictionary/toHeaders helpers. AnisetteDataResponse and
  AnisetteHeaderResponse each expose OTP/MID initializers; only AnisetteDataResponse adds the throwing dictionary
  initializer.
- AnisetteKitLogging exposes isLoggingEnabled and setLogging (_:) plus public debugLog, verboseLog and formatLogMessage
  functions. safeTimeZoneAbbreviation (for:date:) is a standalone public helper.

The public provider protocol and header model are available capabilities; they do not imply that the package itself has
an endpoint registry, server rotation policy, HTTP client for arbitrary Anisette servers, session auth API, or 2FA API.
No such AnisetteKit symbol was found at this pin. README descriptions are not extra declarations.

## 7. Internal execution flow

AnisetteClient stores provisioning directory, client metadata, lookup URL, required library names, provider and
routing-info cache. If no provider is supplied, macOS selects NativeAnisetteDataProvider; other platforms select
UnicornAnisetteDataProvider. Both built-ins report that local libraries are required. Initialization asks the caller
resolver for a directory and checks that each named path exists. This is an existence check, not signature, digest,
architecture, file-type, or provenance validation.

getAnisetteData selects a blob through resolveProvisioningBlob, passes it to provider.getAnisetteHeaders, overlays
generated OTP/MID and default/request metadata, converts to a dictionary, and returns the dictionary plus a blob only
when provisioning created one. If no reusable blob is present, the internal provisioning method contacts Apple and calls
provider startProvision and endProvision around the SPIM/CPIM/PTM/TK exchange. The built-in macOS provider invokes the
host bridge (`*_c`); the Unicorn provider invokes the emulator bridge (`*_uc`). An injected provider such as SideSign’s
remote adapter handles those provider hooks without executing the local ADI files.

~~~mermaid
sequenceDiagram
    participant C as Caller
    participant AK as AnisetteClient
    participant F as Blob storage
    participant A as Apple provisioning endpoints
    participant P as AnisetteDataProvider
    participant B as anisette_core C ABI
    participant D as Caller-supplied ADI libraries
    participant R as Configured remote provider
    C ->> AK: getAnisetteData(identifier, storage, headers)
    AK ->> F: Resolve existing adi.pb
    opt No reusable blob
        AK ->> A: GET lookup; parse start and finish URLs
        A -->> AK: Start and finish URLs
        AK ->> A: POST start request
        A -->> AK: SPIM plist
        AK ->> P: startProvision(identifier, SPIM)
        alt Built-in Native or Unicorn provider
            P ->> B: start_provision_c or start_provision_uc
            B ->> D: ADIProvisioningStart(SPIM)
            D -->> B: CPIM and session
            B -->> P: CPIM and session
        else SideSign remote provider
            P ->> R: WebSocket identifier and SPIM
            R -->> P: CPIM and session
        end
        P -->> AK: CPIM and session
        AK ->> A: POST CPIM to finish URL
        A -->> AK: PTM and TK plist
        AK ->> P: endProvision(identifier, session, PTM, TK)
        alt Built-in Native or Unicorn provider
            P ->> B: end_provision_c or end_provision_uc
            B ->> D: ADIProvisioningEnd(PTM, TK)
            D -->> B: New adi.pb
            B -->> P: New adi.pb
        else SideSign remote provider
            P ->> R: WebSocket PTM and TK
            R -->> P: New adi.pb
        end
        P -->> AK: New adi.pb
        AK ->> F: Persist in disk mode or return to caller
    end
    AK ->> P: getAnisetteHeaders(identifier, adi.pb)
    alt Built-in Native or Unicorn provider
        P ->> B: get_anisette_headers_c or _uc
        B ->> D: ADIOTPRequest
        D -->> B: OTP and MID
        B -->> P: OTP and MID
    else SideSign remote provider
        P ->> R: identifier and adi.pb over HTTP
        R -->> P: OTP and MID
    end
    P -->> AK: OTP and MID
    AK -->> C: Header dictionary and optional new blob
~~~

For direct disk mode, any existing adi.pb path is read and passed to the provider; the client does not automatically
fall back to reprovisioning after a malformed/stale stored blob fails. A new blob is written after provisioning. For
memory (existingBlob:) only a nonempty provided blob is reused; otherwise provisioning runs and returns a new blob to
the caller. Memory mode does not intentionally persist the blob as its storage policy, but built-in native providers may
materialize adi.pb transiently under the provisioning directory; the client schedules best-effort cleanup of that
identifier directory after header retrieval. Routing info is separately cached in memory per UUID and may be persisted
to a file.

The local source boundary ends at the ADI entry points resolved by the bridge: for example
`ADILoadLibraryWithPath`, `ADISetProvisioningPath`, `ADISetAndroidID`, `ADIProvisioningStart/End`, and
`ADIOTPRequest`. AnisetteKit and its host/emulator loaders are source-available; `libstoreservicescore.so` and
`libCoreADI.so` are caller-supplied runtime files absent from the AnisetteKit checkout. Their function bodies and
behavior cannot be established from the wrapper calls. The host path loads the ELF files through AnisetteKit’s
macOS-specific loader; the Unicorn path creates an ARM64 emulator VM and loads the ELF files as guest libraries. The
injected remote provider bypasses local ADI execution, although the Darwin package target still has a Unicorn build/link
dependency. No ADI library was downloaded or run.

## 8. Anisette data model

The header model contains the following optional strings plus an optional Date; no additional represented device
characteristics were found. “Required” below means not enforced as required by the Swift type; other consumers may
impose stricter validation.

| Property        | Serialized header / type                         | Default or source                                                                   | Validation, persistence, sensitivity                                                                               |
|-----------------|--------------------------------------------------|-------------------------------------------------------------------------------------|--------------------------------------------------------------------------------------------------------------------|
| machineID       | X-Apple-I-MD-M; optional String                  | Provider response; no hard-coded default                                            | No nonempty/format validation in response type; returned as auth metadata; sensitive identifier.                   |
| oneTimePassword | X-Apple-I-MD; optional String                    | Provider response on each call; source does not establish distinctness or freshness | No format/expiry check; authentication-sensitive.                                                                  |
| localUserID     | X-Apple-I-MD-LU; optional String                 | Default fixed 64-character value ending in 1                                        | Static default; overrideable; no validation; identifying metadata.                                                 |
| routingInfo     | X-Apple-I-MD-RINFO; optional String              | Default 17106176; may be learned from HTTP response header or plist and cached      | Per UUID in memory; learned values can be written to rinfo; no freshness check.                                    |
| deviceID        | X-Mme-Device-Id; optional String                 | Defaults to uppercase UUID string supplied by caller                                | Caller-controlled identifier, sent with provisioning requests.                                                     |
| serialNumber    | X-Apple-I-SRL-NO; optional String                | Default 0                                                                           | Static placeholder default; no validation.                                                                         |
| clientInfo      | X-MMe-Client-Info; optional String               | Default Apple-style Mac model/OS string; client property can override               | Product/client metadata; not proof of actual host model.                                                           |
| userAgent       | User-Agent; optional String                      | Default AuthKit/macOS user agent                                                    | Static client metadata; overrideable.                                                                              |
| date            | X-Apple-I-Client-Time; optional Date             | Defaults to current time if date and explicit clientTime are both absent            | Serialized as ISO-8601; no clock-skew policy.                                                                      |
| clientTime      | X-Apple-I-Client-Time; optional String           | Takes precedence over date if supplied                                              | String not validated; same serialized header as date.                                                              |
| locale          | X-Apple-Locale; optional String                  | Default en_US                                                                       | No locale validation.                                                                                              |
| timeZone        | X-Apple-I-TimeZone; optional String              | Default UTC                                                                         | No zone validation in this model.                                                                                  |
| contentType     | Content-Type; optional String                    | Default plist MIME type                                                             | Request construction header; overrideable.                                                                         |
| accept          | Accept; optional String                          | Default */*                                                                         | Request construction header; overrideable.                                                                         |
| rawHeaders      | Not independently serialized; dictionary storage | Defaults empty; filled when converting from dictionary                              | Unknown incoming keys are retained in this property but lost when typed fields are converted back to a dictionary. |

The exact mapping and default assignments are in AnisetteRequestHeaders.swift, AnisetteHeadersDTO.swift, and
Constants.swift. The provider response value contains only OTP and machineID; the remaining headers are assembled by the
client and caller overrides. The AnisetteKit response model has no expiry timestamp or freshness flag. SideSign
separately requires a larger, nonempty 11-field AnisetteData model before it calls account authentication.

## 9. Data acquisition

The built-in local providers invoke the C ABI that loads/executes the caller-supplied ADI shared libraries. The “local”
part describes ADI computation; first provisioning uses Apple’s network service to exchange SPIM/CPIM/PTM/TK and create
adi.pb. Reusing a blob avoids that provisioning exchange but still calls the provider to obtain headers.

The protocol permits injected providers with different ownership models. Built-in providers execute ADI locally, while
SideSign’s RemoteAnisetteDataProvider contacts its configured server over HTTP/WebSocket for provider hooks. On a cache
miss, the high-level AnisetteClient still performs the Apple provisioning exchange and passes SPIM/CPIM/PTM/TK through
the selected provider. These are alternative provider paths; the exact remote server implementation is outside the
AnisetteKit repository.

## 10. Provider configuration and selection

| Configuration      | AnisetteKit behavior                                                                                                                                | SideSign / app behavior                                                                                                                                          |
|--------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| Provider selection | Optional provider injected into initializer; otherwise OS-dependent built-in selection                                                              | SideSign AnisetteMode selects remote server, local ODA, or remote-ODA metadata/library mode; SideStore decides its mode before constructing/calling AnisetteKit. |
| Endpoint           | lookupURL is public initializer input and defaults to the Apple GSA lookup URL                                                                      | Remote server URL is provided to SideSign’s adapter by its caller/configuration. It is not AnisetteKit’s Apple lookup URL.                                       |
| Persistence        | No provider URL preference store or registry in the package                                                                                         | UserDefaults/settings and SideStore/SideSign managers own app-level server configuration, rotation, Keychain blob, and ODA metadata URLs.                        |
| Validation         | Constructor stores lookupURL; response provisioning URLs are passed through URL(string:). No host/scheme allowlist is present in the reviewed path. | Server selection and configured URL parsing are in SideSign/app code, outside this package.                                                                      |
| TLS / redirects    | Requests use URLSession.shared; no custom pinning, redirect delegate, TLS policy, injected session, or explicit redirect prohibition found          | Remote adapter uses its own transport code and must be reviewed as a separate trust path.                                                                        |
| Runtime switching  | Client’s provider and lookupURL are immutable let properties; construct another client to change them                                               | App settings and manager lifecycles govern changes; exact effects depend on the caller path.                                                                     |

~~~mermaid
flowchart TD
    APP[SideStore / caller chooses mode] --> MODE{Mode}
    MODE -->|on device ODA| ODA[SideSign local provider path]
    ODA --> AKL[AnisetteClient with built-in local provider]
    MODE -->|remote server| REM[SideSign RemoteAnisetteDataProvider]
    REM --> AKR[AnisetteClient with injected remote provider]
    AKL --> APPLE[AnisetteKit lookupURL and Apple provisioning endpoints on blob miss]
    AKR --> APPLE
    REM --> SERVER[Separately configured server endpoint]
    AKL --> LIBS[Caller-resolved ADI libraries]
~~~

No URL safety property should be inferred from HTTPS defaults alone. The default lookup URL is HTTPS, but the public
initializer can accept another URL and parsed response URLs are not constrained in this code. URLSession applies
platform defaults; custom pinning/redirect controls are absent. These source observations describe the library boundary,
not a demonstrated exploit or live server behavior.

## 11. Data freshness and caching

There is no explicit expiry, timestamp acceptance window, server freshness marker, or stale-response fallback in
AnisetteKit’s stored-blob path. Disk mode treats path existence as sufficient to reuse adi.pb; memory mode treats any
nonempty caller-supplied Data as reusable. A provider may reject unusable input, but the client does not inspect the
blob schema or retry provisioning on such rejection.

A new OTP/MID is requested from the provider on each getAnisetteData call. The client does not cache that pair itself.
It caches routing info by UUID with a lock and reads/writes the rinfo file as a secondary persistence path. Separately,
SideSign caches remote validated data for 30 seconds by server URL and UUID only, not by custom headers or supplied
blob; that can reuse a prior result after those inputs change within the cache window. A plist-provided/HTTP-provided
routing value is not an Anisette freshness guarantee. This describes source-level reuse behavior, not demonstrated auth
failure.

**Unresolved:** source cannot establish Apple-side validity duration for OTP/MID or the ADI blob, nor whether Apple
accepts a given header set at a later time. No automatic retries are visible in the AnisetteKit request path. The caller
owns blob retention, invalidation, and retry policy.

~~~mermaid
stateDiagram-v2
    [*] --> NoReusableBlob
    [*] --> ReusableDiskBlob: Disk file already exists
    [*] --> CallerOwnedBlob: Nonempty memory blob supplied
    NoReusableBlob --> Provisioning: Disk file absent or memory input nil/empty
    Provisioning --> Provisioned: Provider endProvision returns adi.pb
    Provisioning --> RecoveryRequired: HTTP, parse, provider, or native error
    Provisioned --> ReusableDiskBlob: Disk write succeeds
    Provisioned --> CallerOwnedBlob: Memory mode returns blob
    ReusableDiskBlob --> ProviderUse: File exists and read succeeds
    CallerOwnedBlob --> ProviderUse: Caller supplies nonempty bytes
    ProviderUse --> HeadersReturned: Provider returns OTP/MID
    ProviderUse --> BlobRejected: Provider throws
    BlobRejected --> RecoveryRequired: Error propagates; no automatic reprovision
    ReusableDiskBlob --> Invalidated: Caller removes/replaces file
    CallerOwnedBlob --> Invalidated: Caller discards/replaces bytes
    Invalidated --> Provisioning: Caller requests fresh provisioning
~~~

Only the source-described transitions are implemented by AnisetteKit. `Invalidated` and the transition back to
provisioning require caller action; the client exposes no blob-deletion or explicit-reprovision method. The diagram does
not claim that a blob is expired or rejected by Apple; those meanings remain unresolved without service behavior.

## 12. SideStore integration

The app-layer provider is separate from the AnisetteKit client. SideStore’s AnisetteProvider chooses on-device versus
remote based on an app setting. Remote mode reads the server list and last-successful URL, decodes an existing ADI blob
from AnisetteConfigManager, resolves the identifier and header overrides, then calls SideSign’s failover API. A newly
returned blob is written back to app configuration. On-device mode is routed through OnDeviceAnisetteManager, which uses
SideSign’s ODA/library manager and also reuses/saves the Keychain-backed blob. These are caller-owned policy and
persistence decisions, not AnisetteKit defaults.

The onboarding sign-in button calls AuthManager.signIn; SignInOperation obtains credentials from its UI handler, fetches
Anisette data, and delegates to AuthManager.signIn. That method delegates to DeveloperPortalProxy and SideSign’s
authentication implementation. After authentication returns, SideStore updates active authentication properties,
account/session state and then proceeds to separate team, certificate, device-registration, profile, signing, and
install flows. Authentication success does not itself prove certificate/key availability, signing success, install
success, or later refresh success.

~~~mermaid
sequenceDiagram
    actor U as User
    participant UI as Sign-in handler
    participant SO as SignInOperation
    participant AP as SideStore AnisetteProvider
    participant SS as SideSign AnisetteDataManager
    participant AK as AnisetteKit client
    participant AC as AuthManager and DeveloperPortalProxy
    participant GSA as SideSign DeveloperPortal authentication
    U ->> UI: Enter Apple account credentials
    UI ->> SO: Credentials and 2FA/account-repair callbacks
    SO ->> AP: Fetch AnisetteData
    AP ->> SS: Mode, identifier, existing blob, headers
    SS ->> AK: getAnisetteData
    AK -->> SS: Header dictionary and optional new blob
    SS -->> AP: Validated AnisetteData and optional blob
    AP -->> SO: Persist returned blob; return AnisetteData
    SO->>AC: signIn(account, password, anisetteData, callbacks)
    AC->>GSA: authenticate
    GSA-->>AC: Account and session or challenge/error
    AC-->>SO: Account and session
    SO->>SO: Update app authentication state
    SO-->>U: Sign-in result; later provisioning is distinct
~~~

This is the SideStore source path, not a byStore implementation contract. Relevant
code: [SideStore AnisetteProvider.swift](../../ref/SideStore/SideStore/Core/Anisette/AnisetteProvider.swift#L12-L71), [OnDeviceAnisetteManager.swift](../../ref/SideStore/SideStore/Core/Anisette/OnDeviceAnisetteManager.swift#L13-L83), [SignInOperation.swift](../../ref/SideStore/SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift#L122-L172),
and [AuthManager.swift](../../ref/SideStore/SideStore/Core/Auth/AuthManager.swift#L140-L190).

## 13. SideSign integration

SideSign is the adapter and higher-level coordinator. Its AnisetteDataManager constructs an AnisetteClient for the
selected AnisetteMode, selects a local or remote AnisetteDataProvider, invokes getAnisetteData with memory storage and
the caller’s blob, validates the result, and returns data plus a new blob. Remote mode caches a validated result for 30
seconds keyed by server URL and identifier; the cache key does not include custom headers or the supplied blob. SideSign
constants also set a 3-second server-validation timeout and 15-second remote request timeout. ODA mode obtains
metadata/libraries and uses the local provider. The adapter’s provider contract is public AnisetteKit API; mode choice,
metadata acquisition, caching, and server protocol belong to SideSign.

SideSign’s RemoteAnisetteDataProvider sends the identifier and ADI state to its configured service. Its header path
tries the v3 headers route when it has a blob and falls back to a legacy root GET; provisioning uses a WebSocket
exchange. SideSign’s remote provider therefore receives provisioning challenge material and can return the two
provider-derived fields. No Apple account password is passed through the AnisetteKit provider hook shown here. The exact
remote server implementation is outside the pinned source.

Relevant
source: [SideSign AnisetteDataManager.swift](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L351-L520), [RemoteAnisetteDataProvider.swift](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/RemoteAnisetteDataProvider.swift#L53-L170),
and [AnisetteData.swift](../../ref/SideStore/Dependencies/SideSign/Sources/Models/AnisetteData.swift#L1-L81).

## 14. GSACryptoKit relationship

**Confirmed:** AnisetteKit does not import or call GSACryptoKit and its Package.swift has no package dependencies.
SideSign declares both packages separately. SideSign’s DeveloperPortal/Authentication.swift imports GSACryptoKit and
uses SRPClient/CryptoUtilities for the Apple account handshake. AnisetteKit supplies/obtains Anisette fields used as
request metadata; it is not the SRP/authentication implementation.

~~~mermaid
flowchart LR
    APP[SideStore sign-in orchestration] --> SS[SideSign]
    SS -->|requests data through provider interface| AK[AnisetteKit]
    AK -->|OTP, MID and request metadata| SS
    SS -->|auth request contains Anisette fields| APPLE[Apple GSA]
    SS -->|SRP, proof and response crypto| GSA[GSACryptoKit]
    GSA --> SS
    SS -->|session and account result| APP
~~~

The product graph and the runtime data flow are different views: GSACryptoKit is a direct SideSign package dependency
and is not called from AnisetteKit. Source
references: [SideSign Package.swift](../../ref/SideStore/Dependencies/SideSign/Package.swift#L32-L76), [SideSign Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L9-L140),
and [GSACryptoKit SRPClient.swift](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L1-L170).

## 15. Apple authentication boundaries

The local source establishes that SideSign sanitizes the Apple ID, builds a client parameter dictionary containing
Anisette fields, creates an SRP client, sends an init request, parses challenge fields, derives password-related
material, computes the proof, sends the complete request, verifies server proof, decrypts the returned payload, parses
account/session identifiers, and fetches an auth token. These request keys, required local response keys and branches
describe this implementation; they do not guarantee Apple’s undocumented protocol semantics or acceptance rules.

The AnisetteKit provisioning protocol is a separate Apple-facing exchange: GET the lookup endpoint, extract start/finish
URLs from a plist, POST the start plist, parse SPIM, POST CPIM to finish, parse PTM/TK, and pass those values to the
provider. Its code does not supply Apple ID/password credentials. A successful provisioning exchange is not a successful
account login.

**Inferred:** Anisette request headers are protocol metadata associated with the authentication requests because
SideSign inserts them into its client data and HTTP request construction. **Unresolved:** server-side validation rules,
exact token semantics, long-term validity, and behavior changes on Apple services cannot be derived conclusively from
this client source.

| Operation | Initiator and owner in the traced app path | AnisetteKit role |
|---|---|---|
| Initial account sign-in | SideStore `SignInOperation` fetches Anisette before calling `AuthManager.signIn`; SideSign performs the authentication exchange and handles challenge callbacks. | Supplies provider data through SideSign; it does not receive credentials or decide whether login succeeded. |
| 2FA/account repair | SideSign authentication invokes callbacks supplied by SideStore; the current authentication context carries its AnisetteData through the challenge flow. | No 2FA API; no evidence of a fresh AnisetteKit acquisition for each code attempt. |
| Stored-session reconstruction | SideStore `AuthManager.getAuthenticatedSession()` reconstructs a SideSign session from stored session fields and fetches fresh Anisette data for that path. | Supplies new Anisette data; it does not validate the stored token with Apple. |
| Portal, certificate, profile, signing, install, refresh | SideStore/SideSign session and later app/device workflows own each operation and its result. | No direct responsibility; a valid provider response proves none of these later steps. |

Sources: [SideStore SignInOperation](../../ref/SideStore/SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift#L122-L172),
[AuthManager session reconstruction](../../ref/SideStore/SideStore/Core/Auth/AuthManager.swift#L99-L120),
and [SideSign authentication](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L18-L222).

Source: [AnisetteClient provisioning and network path](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L231-L390), [SideSign Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L18-L222)
and [auth token parsing](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L389-L465).

## 16. Two-factor authentication

SideSign’s authentication layer detects additional verification/account-repair response branches and invokes callback
closures provided by the app. SideStore’s SignInOperation supplies UI handlers for account repair and verification. The
SideSign authentication implementation builds trusted-device or phone verification requests, parses results, and can
retry an incorrect code or report rate limiting. AnisetteKit has no 2FA interface.

In the inspected SideSign path, the verification context includes AnisetteData; recursive/repeated auth handling reuses
the current authentication context and task-local pushed-code guard rather than showing a new Anisette acquisition at
each challenge. This is the source-visible behavior, not a claim every UI flow always reuses data. Verification codes
are supplied through app callbacks; no live challenge was run.

Sources: [SideSign challenge and callbacks](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L12-L24), [2FA request/validation](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L582-L925), [SideStore sign-in callbacks](../../ref/SideStore/SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift#L145-L164).

## 17. Authentication session lifecycle

SideSign’s Session value carries DSID, auth token and related Anisette/Xcode/machine-password/date fields. Its isValid
property checks expirationDate against the current time; if expirationDate is nil, it returns true. This is a local time
check, not server validation. SideStore’s AuthManager uses app-owned credential/token properties and account/team
persistence; DeveloperPortalProxy obtains session context for later portal calls. A stored token’s presence is not proof
that Apple still accepts it.

~~~mermaid
stateDiagram-v2
    [*] --> NoSession
    NoSession --> AcquiringAnisette: Sign-in begins
    AcquiringAnisette --> Authenticating: Provider returns usable fields
    AcquiringAnisette --> NoSession: Provider failure
    Authenticating --> VerificationPending: Apple requests more verification
    VerificationPending --> Authenticating: User submits code
    Authenticating --> Authenticated: Session returned
    Authenticating --> NoSession: Authentication rejected or cancelled
    Authenticated --> Authenticated: Session date check passes
    Authenticated --> SessionExpired: Expiry date reached
    SessionExpired --> AcquiringAnisette: Reauthentication requested
~~~

This lifecycle intentionally keeps provider availability separate from account authentication and session validity.
Source: [SideSign Session.swift](../../ref/SideStore/Dependencies/SideSign/Sources/Models/Session.swift#L11-L49), [SideStore AuthManager.swift](../../ref/SideStore/SideStore/Core/Auth/AuthManager.swift#L20-L120),
and [DeveloperPortalProxy.swift](../../ref/SideStore/SideStore/Core/Auth/DeveloperPortalProxy.swift#L242-L270).

## 18. Network transport

AnisetteKit uses URLSession.shared for its provisioning requests. It requires an HTTP status exactly equal to 200; a
non-HTTP response maps to status -1. It has no explicit request timeout, retry policy, response-size limit, custom
session injection, TLS pinning, or redirect delegate in the reviewed request path. URLSession and platform defaults
still apply; absence of custom configuration is not a claim that TLS is disabled.

The request starts with the configured lookupURL. Start and finish URLs are taken from a returned plist and parsed as
URL values without an explicit scheme/host allowlist. Plist parsing expects specific nested keys and base64 strings. The
remote SideSign adapter is separate: it uses URLSession for its HTTP/WebSocket server protocol and has its own SideSign
timeout constants and fallback logic. Do not attribute SideSign’s remote-server controls to AnisetteKit.

Relevant
source: [AnisetteClient requests](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L315-L390), [AnisetteConstants URLs](../../ref/sources/AnisetteKit/Sources/Constants.swift#L11-L55),
and [SideSign remote provider](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/RemoteAnisetteDataProvider.swift#L53-L170).

## 19. Provider trust model

~~~mermaid
flowchart LR
    APP[byStore / SideStore] -->|identifier, headers, optional ADI blob| P[Provider implementation]
    P -->|OTP and MID used in authentication| APPLE[Apple authentication service]
    AK[AnisetteKit] -->|lookup and provisioning payloads| APPLE
    P -->|if remote mode: identifier, blob, SPIM/CPIM workflow data| SERVER[Configured remote service]
    SERVER -->|provider response can influence OTP and MID| P
    FS[Caller-supplied ADI libraries] -->|native code loaded or emulated| AK
    AK -->|library outputs and returned headers| APP[Caller]
~~~

**Confirmed behavior:** a remote provider is an active protocol participant, not a passive transport proxy. It receives
identifier/blob and provisioning messages in the adapter path and provides the two generated response fields.
**Potential consequence:** a dishonest or compromised provider can observe the inputs it receives and influence the
values consumed by the caller. **Preconditions:** caller selects/configures that remote provider and reaches its flow.
**Demonstrated impact:** none; this was a static audit, and server internals were not inspected. **Local library
boundary:** AnisetteKit verifies named files exist, but does not attest their source or digest in the client
constructor. SideSign remote-ODA metadata/archive URLs are supplied through configured metadata/fallback sources and
are not restricted by a scheme/host allowlist in the reviewed path. Its archive digest is optional; a mismatch is
logged but extraction continues, and a missing digest is accepted. It then checks that required library filenames
exist. These are SideSign acquisition concerns, not behavior of the AnisetteKit client.
[SideSign library download/hash path](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L566-L678)

If the remote provider is not selected, this particular server trust boundary does not apply. Apple provisioning traffic
can still occur on first provisioning with the default local provider.

| Boundary | Data exchanged | Validation in the pinned path | Trust assumption and failure consequence | byStore requirement |
|---|---|---|---|---|
| AnisetteKit to Apple provisioning | Device/header metadata; empty start plist; CPIM; Apple returns SPIM, PTM and TK. | HTTP 200 plus expected plist keys and base64 values. The configured lookup URL and returned start/finish URLs have no explicit scheme/host allowlist. | The caller trusts the configured lookup and returned endpoints. A misconfigured or compromised endpoint can receive metadata and provisioning messages; exploitability was not tested. | Require HTTPS and approved Apple hosts for each request/redirect; bound time and response size. |
| SideSign remote provider to configured server | Identifier; existing ADI blob for v3 headers; identifier/SPIM over WebSocket; CPIM returned; PTM/TK; ADI blob and OTP/MID returned. | Status/JSON/Base64 shape checks; SideSign/AnisetteKit do not establish a host allowlist or pin the server certificate. Empty OTP/MID is later rejected by SideSign’s 11-field validator. | The selected server sees the inputs above and can affect the data used by authentication. The provider interface does not pass Apple passwords or 2FA codes. | Make server choice and trust domain explicit; avoid failover to another operator without policy/consent; validate outputs and redact state. |
| SideSign ODA metadata/archive to local ADI libraries | Configured metadata/fallback URL, metadata-provided archive URL or inline bytes, optional digest, ZIP and extracted `.so` files. | No archive URL scheme/host allowlist; optional digest may be absent or mismatched; required filenames are checked after extraction. | The metadata/archive source can supply code later loaded by the host bridge or executed in the Unicorn VM. Exploitability was not tested. | Allowlist HTTPS sources, require a pinned digest, inspect archive handling, ABI/architecture and licensing before extraction or execution. |
| AnisetteKit to local ADI libraries | Library directory; 16-byte UUID from the high-level client; ADI blob; SPIM/PTM/TK; native provider filesystem paths. | Initial library check verifies directory and named-path existence only; no digest, signature, file type or architecture attestation. | The host loader invokes resolved library entry points; the Unicorn path executes guest ARM64 code. Untrusted or incompatible libraries can fail or affect provider execution. | Pin artifact origin and digest, verify architecture/ABI and license, and keep low-level calls behind a length-checked adapter. |

The ordinary `URLSession` TLS policy still applies, but it does not create an application allowlist or operator trust
policy. SideStore’s configured server list and AltSideStore’s automatic candidate set are app-level inputs; neither
changes the AnisetteKit URL behavior. In SideStore/AltSideStore failover, the same supplied ADI blob can be tried with
more than one configured remote server.

## 20. Sensitive data and logging

The API handles OTP/MID, device identifier, routing metadata, ADI blob, and provisioning messages. Apple account
credentials and account-session tokens are handled in the higher SideSign/SideStore authentication layer, not by
AnisetteKit’s provider interface. The ADI blob and one-time/header values should be treated as authentication-sensitive
even though this source audit did not establish Apple’s precise lifetime rules.

AnisetteKit’s logging switch defaults disabled and gates verboseLog, but debugLog prints unconditionally. Client verbose
messages include endpoint URLs, statuses, byte counts, and provider session numbers; parse-error debug messages expose
plist key names rather than plist values. The formatter does not perform value redaction. SideSign forwards its logging
switch to AnisetteKit, but that does not silence direct debugLog calls.

SideSign authentication source also logs protocol details at verbose/debug levels, including sanitized account
identifier and handshake values. Keep production verbose/debug output disabled or redact at call sites; treat captured
logs as sensitive. No credential or token was accessed during this review. Do not place raw Anisette values, ADI blobs,
Apple credentials, codes, or sessions in logs.

Sources: [AnisetteKit logging](../../ref/sources/AnisetteKit/Sources/AnisetteKitLogging.swift#L11-L85), [client log sites](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L236-L280),
and [SideSign authentication logging/requests](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L26-L140).

## 21. Parsing and validation

AnisetteKit’s high-level response parsing checks that provisioning lookup plist keys and the expected nested response
fields exist and that SPIM/PTM/TK values are base64-decodable. It requires HTTP 200 before parsing those response
bodies. It does not impose nonempty OTP/MID checks when constructing AnisetteDataResponse, validate Anisette field
formats, cap response size, or validate ADI blob contents before handing them to the provider.

AnisetteHeadersDTO uses case-insensitive key lookup by default and exact lookup when requested. It accepts optional
fields; typed conversion does not reject missing/empty values. SideSign’s separate validateAndCreateAnisetteData checks
eleven required values for presence and nonemptiness before account-authentication use. That stricter validation belongs
to SideSign, not AnisetteKit.

The C/native boundary has its own return/error parsing and memory/data assumptions. Built-in provider methods accept an
`identifier: [UInt8]`, while the C ABI receives only a pointer and no length. The high-level client supplies the exact
16 bytes of a UUID. A direct public provider call is not length-checked, and `format_uuid_string` unconditionally reads
bytes 0 through 15; a shorter array therefore reaches an out-of-bounds native read. This is a confirmed unsafe public
boundary for malformed direct callers, not a demonstrated exploit. Keep provider hooks behind the high-level UUID API
or reject any identifier whose count is not 16 before entering C.

## 22. Error taxonomy and propagation

| Failure stage                           | AnisetteKit behavior                                                    | Mapping / fallthrough                                                                            |
|-----------------------------------------|-------------------------------------------------------------------------|--------------------------------------------------------------------------------------------------|
| Invalid local library resolver/path or missing library | throws librariesNotFound during client initialization       | Resolver errors may propagate; validation checks directory and named-path existence only.       |
| SideSign provider mode or server list absent | SideSign throws modeNotConfigured or noServersConfigured             | These are SideSign configuration errors, not AnisetteKit failures.                              |
| Apple lookup/start/finish transport     | typed httpError unless status is exactly 200                            | URLSession/Foundation transport errors propagate.                                                |
| Apple plist or required field malformed | invalidResponse with stage reason                                       | No automatic reprovision/retry loop.                                                             |
| Native initialization, symbol, or ADI operation | Provider/native errors or parsed C error JSON propagate          | Loader, symbol, and ADI categories are not uniform; native status mapping is source-visible.     |
| Persisted blob unreadable or rejected    | File read/Foundation or provider error propagates                       | Contents and provider compatibility are not checked first; no automatic reprovision follows.    |
| ADI blob write or transient cleanup       | Write errors may propagate; memory cleanup ignores removal errors       | If blob resolution throws before returning, the later cleanup defer is never installed.          |
| Caller validation                       | no AnisetteKit schema check for OTP/MID emptiness                       | SideSign later throws invalidAnisetteData for required/missing/empty fields.                     |
| Cancellation                             | No AnisetteKit cancellation-specific error or recovery mapping          | Awaited URLSession work follows platform cancellation behavior; synchronous native calls continue. |
| Authentication rejection / challenge    | Not an AnisetteKit error category                                       | SideSign maps Apple response codes and calls UI callbacks.                                       |

~~~mermaid
flowchart TD
    CALL[AnisetteClient.getAnisetteData] --> BLOB{Blob reusable?}
    BLOB -->|no| LOOKUP[Apple lookup or provisioning HTTP]
    LOOKUP -->|transport or status failure| HTTP[httpError or Foundation error]
    LOOKUP -->|plist shape failure| PARSE[invalidResponse]
    LOOKUP -->|valid SPIM| START[provider.startProvision]
    START -->|provider/native failure| ADI[typed provider or ADI error]
    START -->|CPIM| FINISH[Apple finish provisioning]
    FINISH -->|transport/status/plist failure| HTTP
    FINISH -->|PTM and TK| END[provider.endProvision]
    BLOB -->|yes| HEADERS[provider.getAnisetteHeaders]
    END --> HEADERS
    HEADERS -->|failure| ADI
    HEADERS -->|OTP/MID returned| OUT[Headers returned; caller validates]
    OUT -->|missing or empty required field| SS[SideSign validation error before auth]
~~~

The public error enum includes invalidArgument, loaderFailed, symbolMissing, readFailure, invalidResponse, adiError,
librariesNotFound, and httpError. In the inspected Swift code, some cases appear to exist for the native/provider
boundary without a direct Swift throw site. This does not mean every failure will use AnisetteError; lower-level
Foundation and provider-specific failures can escape. The invalidResponse description attributes the failure to Apple
even where the injected provider could be responsible.

The client does not distinguish an invalid persisted blob from other provider/ADI failures or automatically remove it.
SideStore and AltSideStore add caller-side, string/code-based invalidation rules; those are narrower app policies, not
AnisetteKit recovery. Authentication rejection, session expiry, and certificate/profile failures belong to later layers.

## 23. Concurrency and state management

AnisetteClient is marked `@unchecked Sendable`. Its routing-info dictionary is guarded by `NSLock`; the filesystem,
provider implementation and native state are outside that lock. No high-level actor or per-identifier provisioning
coordinator is supplied. The following are source control-flow facts; effects on a real Apple/ADI runtime were not tested.

| Owner/path | Shared state and serialization | Cancellation and cleanup | Classification |
|---|---|---|---|
| AnisetteClient | Routing-info map is locked. Blob files use caller-selected `<provisioningDir>/<UUID>/`; same-identifier misses are not coalesced. | No custom cancellation handler. Cancellation can reach awaited URLSession operations through platform APIs; it is not checked before/after native calls. | Concurrent same-ID requests may overlap on one file path; outcome is untested. |
| macOS Native bridge | `g_adi` and `g_ssc` are process-global and mutate during load/setup; this file has no mutex. Setup changes provisioning path and Android ID for each identifier. | C `cancel_provision_c` resolves and calls `ADIProvisioningDestroy`; the C header declares it, but no Swift provider wrapper/client call uses it. It does not interrupt a synchronous ADI call already on the stack. | Initialization/setup can race under simultaneous direct calls; actual corruption is not demonstrated. |
| Unicorn bridge | One process-global `EmulatorVM`; `g_vm_mutex` serializes each C entry point. It does not cover the full provisioning transaction across Apple HTTP awaits. | `cancel_provision_uc` takes the same mutex and invokes session destruction after acquiring it; it cannot preempt a currently running emulator call. Guest execution is invoked with zero timeout and instruction limit. | Per-call execution is serialized; cross-step interleaving remains possible and is untested. |
| SideSign remote provider | A locked static registry owns WebSocket tasks by numeric session. `AnisetteDataManager` is `@unchecked Sendable` with mutable `activeMode`, cache and `isCaching` fields that have no common lock/actor. | Start errors cancel the socket; `endProvision` removes it and closes it with `defer`. `cancelAll()` exists but no call site was found. If AnisetteKit fails after `startProvision` returns and before `endProvision`, no provider cleanup hook runs and the registry entry remains. | Registry retention on that path is source-confirmed; socket/server lifetime after the failure is untested. |

**Cancellation trace:** Swift task cancellation can interrupt an awaited network operation according to URLSession behavior,
but AnisetteKit has no `withTaskCancellationHandler`, `Task.checkCancellation`, or Swift provider cancellation method.
Built-in provider methods are synchronous implementations of async protocol requirements. If cancellation arrives
while a native C call is running, the native call continues until it returns; no C cancellation function is invoked.
The Unicorn cancel entry point also waits for `g_vm_mutex` and `run_vm_procedure` is called with no timeout or
instruction-count bound. A returned remote provisioning session can remain in the static registry if the following
Apple finish request fails or is cancelled. The public API itself has no callbacks, so callback-once semantics do not
apply at this layer. No general retry or cleanup operation is guaranteed to be idempotent.

**Confirmed source behavior and unresolved effects:** the C ABI declares cancellation entry points, but the pinned
Swift wrappers and AnisetteClient do not call them. The native bridge calls are synchronous and there is no task/owner
release hook that can interrupt an in-flight call. This confirms missing cancellation propagation at the integration
boundary; whether it causes user-visible hangs or native state corruption requires runtime validation. The macOS
process-global loader state has no mutex in its bridge, while the Unicorn bridge serializes individual C entry points,
not the entire multi-request provisioning transaction.

**Prioritized findings:**

- **P1, caller-safety defect:** low-level provider methods accept arbitrary byte arrays, while the native UUID formatter
  reads 16 bytes. Keep these hooks private to a UUID-validated adapter or check length before entering C.
- **P1, cleanup/cancellation gap:** cancellation does not reach native work, and a memory-mode error while resolving a
  blob can occur before best-effort cleanup is installed. Add cancellation-aware ownership and cleanup before exposing
  cancellation/retry as reliable behavior.
- **P1, concurrency risks:** macOS global loader state is not locked; same-identifier disk provisioning is not
  coalesced; SideSign cache/mode fields are mutable without common actor/lock protection. Source confirms the shared
  state/control flow; races and corruption are not runtime-demonstrated.
- **P2, resource/lifetime risks:** Unicorn guest allocations accumulate in its process-global VM, and a successful
  remote `startProvision` can leave a registered WebSocket task if the Apple finish phase fails before `endProvision`.
  Thresholds and server/socket effects remain untested.

## 24. Resource and persistence ownership

| State or resource | Owner and location | Protection/lifetime evidenced in source | Important limitation |
|---|---|---|---|
| AnisetteKit disk `adi.pb` and `rinfo` | Caller-selected `<provisioningDir>/<lowercase UUID>/` | Ordinary files; AnisetteKit sets no explicit file-protection attributes, account key, provider key, or expiry. | Reuse checks `adi.pb` path existence, then reads bytes. No content, integrity, account, device, provider, or age validation. |
| AnisetteKit memory-mode blob | Caller supplies and owns returned `Data` | Reuses a supplied nonempty blob; newly provisioned blob is returned to caller. | Built-in native code may use transient files. Best-effort directory deletion is installed only after blob resolution succeeds, so an error during provisioning can bypass that cleanup. |
| SideStore ADI blob and identifier | SideStore Keychain wrapper | Keychain service uses app bundle identity; entries are marked `afterFirstUnlock` and synchronizable. | Not explicitly keyed to an Apple account. Synchronization across devices depends on OS/iCloud Keychain behavior and was not exercised. |
| SideStore ODA libraries/provisioning files | App Group hidden directory or Application Support, selected by the ODA manager | Application/container filesystem boundaries; no stronger per-file protection was identified in the traced path. | The directory and UUID scope do not establish library provenance or account isolation. |
| SideSign remote result cache | In-memory `AnisetteDataManager` cache | 30 seconds, keyed by server URL and UUID. | Custom headers and existing blob are omitted from the key; mutable cache/mode fields are not protected by one actor/lock. |
| AltSideStore duplicate ADI blob | `UserDefaults["SideSign.anisetteAdiBlob"]`, in addition to Keychain | Defaults value is written on successful acquisition; the source comment describes later OTP-refresh use. | No read site was found in the pinned SideSign/AltSideStore search; shown Keychain purge paths do not remove this copy. |
| C response strings | Native C ABI output pointer | Swift provider wrappers call `free_c_string` in `defer` after parsing. | Ownership for internal allocations inside separately supplied ADI libraries is outside this source checkout. |
| Native execution state | macOS global loader pointers; process-global Unicorn VM | No macOS bridge mutex or deinitializer was found. Unicorn uses a process-global VM and per-entry mutex. | Unicorn’s 512 MiB guest heap uses a bump allocator; `free` is a no-op and the VM is not deleted, so guest allocations accumulate for process lifetime. Exhaustion frequency is untested. |
| Network and WebSocket tasks | `URLSession.shared`; SideSign static WebSocket task registry | `endProvision` normally removes/closes the registered task; a lock protects registry operations. | `cancelAll()` has no call site found; an error after successful start and before end can leave a registry entry. |

These storage choices mean that changing provider mode does not itself guarantee state migration or invalidation. In the
SideStore path a blob may be reused for remote or ODA requests through the same Keychain-backed configuration. Treat
the stable UUID as pseudonymous, linkable device state when sent to a remote provider; the source does not make it an
Apple account identifier. No downloaded ADI library or native runtime was inspected or executed.

## 25. Complete consumer crosswalk

| Consumer            | Source                                                                                                                                                                                                                                   | API or behavior                                                                                            | Return/error/state use                                                                                         | Workflow                                              |
|---------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------|----------------------------------------------------------------------------------------------------------------|-------------------------------------------------------|
| SideStore app       | [AnisetteProvider.swift](../../ref/SideStore/SideStore/Core/Anisette/AnisetteProvider.swift#L12-L71)                                                                                                                                     | SideSign fetch/failover; identifier, blob, custom headers                                                  | Stores new blob and last successful server preference; forwards outdated-server callback                       | Remote Anisette acquisition before sign-in.           |
| SideStore app       | [OnDeviceAnisetteManager.swift](../../ref/SideStore/SideStore/Core/Anisette/OnDeviceAnisetteManager.swift#L13-L83)                                                                                                                       | SideSign ODA manager and remote ODA metadata mode                                                          | Reuses Keychain-backed blob and saves new blob; actor serializes manager calls                                 | On-device Anisette acquisition.                       |
| SideStore app       | [AnisetteConfigManager.swift](../../ref/SideStore/SideStore/Core/Anisette/AnisetteConfigManager.swift#L1-L220)                                                                                                                           | Imports AnisetteKit; builds header and device configuration                                                | Owns app settings/Keychain state; AnisetteKit header types cross this boundary                                 | Shared account/device metadata setup.                 |
| AltSideStore app    | [AnisetteConfigManager.swift](../../ref/AltSideStore/SideStore/Core/Anisette/AnisetteConfigManager.swift#L1-L220), [OnDeviceAnisetteManager.swift](../../ref/AltSideStore/SideStore/Core/Anisette/OnDeviceAnisetteManager.swift#L13-L83) | Directly imports AnisetteKit; creates AnisetteRequestHeaders and calls SideSign’s ODA manager              | App-level header/Keychain state and local-provider flow; policy is modified in AltSideStore’s AnisetteProvider | Fork-specific sign-in preparation.                    |
| SideSign package    | [AnisetteDataManager.swift](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L351-L520)                                                                                                              | constructs AnisetteClient, calls getAnisetteData, validates 11 fields                                      | Returns validated model and optional blob; remote-mode cache/failure handler                                   | Provider coordination for authentication callers.     |
| SideSign package    | [RemoteAnisetteDataProvider.swift](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/RemoteAnisetteDataProvider.swift#L53-L170)                                                                                                 | implements AnisetteDataProvider hooks and server protocol                                                  | HTTP/JSON and WebSocket errors; session task registry                                                          | Configured remote provider and provisioning exchange. |
| SideSign package    | [Models/AnisetteData.swift](../../ref/SideStore/Dependencies/SideSign/Sources/Models/AnisetteData.swift#L1-L81)                                                                                                                          | maps 11-field model to/from AnisetteRequestHeaders                                                         | Adapter to AnisetteKit DTO; model used by auth                                                                 | Authentication request input.                         |
| SideSign package    | [DeveloperPortal/Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L18-L222)                                                                                                  | consumes AnisetteData while using GSACryptoKit for SRP                                                     | Parses/authenticates Apple response; typed auth/session outcomes                                               | Apple account login and challenge path.               |
| SideSign package    | [Logging.swift](../../ref/SideStore/Dependencies/SideSign/Sources/Logging.swift#L9-L21), [Constants.swift](../../ref/SideStore/Dependencies/SideSign/Sources/Constants.swift#L132-L162)                                                  | Forwards SideSign logging switch into AnisetteKit and re-exports Anisette constants/timeouts               | Logging enable state and shared package configuration                                                          | Shared package support.                               |
| SideSign CLI target | [CommandHandler.swift](../../ref/SideStore/Dependencies/SideSign/CLI/CommandHandler.swift#L660-L710)                                                                                                                                     | Creates AnisetteDataManager; may set deviceID in AnisetteRequestHeaders; supports configured mode/failover | Consumes AnisetteData and optional new ADI blob; has an outdatedV1Server callback                              | CLI acquisition path, separate from the iOS app.      |
| Tests               | [AnisetteKitTests.swift](../../ref/sources/AnisetteKit/Tests/AnisetteKitTests/AnisetteKitTests.swift#L1-L135)                                                                                                                            | exercises header/provider and provisioning paths                                                           | Contains online Apple provisioning expectations and diagnostics                                                | Not run; test code is not a production caller.        |
| AltSideStore app    | [AnisetteProvider.swift](../../ref/AltSideStore/SideStore/Core/Anisette/AnisetteProvider.swift#L1-L386)                                                                                                                                  | modified provider policy over the same SideSign API                                                        | Adds platform/clientInfo rules, diagnostics and blob invalidation                                              | Fork-specific sign-in preparation.                    |

The SideStore/AltSideStore reference projects share the same pinned SideSign submodule commit. The package’s test target
is included in the crosswalk to distinguish test-only usage from app paths. No consumer found for AnisetteHeaderResponse
or the public logging formatter in the traced production path.

## 26. SideStore versus AltSideStore

Both app checkouts consume the same SideSign submodule revision and share the core SideSign authentication/provider
boundary. The meaningful differences are in the app-level policy around provider selection, metadata, server selection,
and blob invalidation.

| Concern             | SideStore                                                                                                               | AltSideStore                                                                                                            |
|---------------------|-------------------------------------------------------------------------------------------------------------------------|-------------------------------------------------------------------------------------------------------------------------|
| Provider mode       | Uses the on-device preference or remote-server preference and configured active server list.                            | Adds a SideInstaller-style Auto policy and forces the app’s legacy on-device toggle off in its provider selection path. |
| Remote server       | Uses configured server candidates, last-successful selection, and SideSign failover.                                    | Adds fixed server candidates/categories, a default server, persisted recent-failure deprioritization, and automatic selection. |
| Header metadata     | Builds headers from app configuration and device values.                                                                | Adds client-info preflight and user-agent/client-info normalization behavior.                                           |
| ADI blob            | Reuses and saves the SideSign-returned blob. Base SignInOperation does not show the same broad auth-error purge policy. | Reuses the supplied blob across candidate attempts; adds selected error-string/one-time Keychain purge paths and a UserDefaults copy. |
| Authentication core | Shared SideSign pin.                                                                                                    | Shared SideSign pin.                                                                                                    |

AltSideStore defaults Auto mode to https://new.ani.sidestore.io, disables the on-device path in Auto mode, adds a
persisted timestamp-based 12-hour recent-failure window, and preflights `/v3/client_info` for the first ordered server
before reusing normalized metadata across candidate attempts. The timestamp is stored in UserDefaults and pruned after
12 hours. Only failures whose description contains one of the selected `anisette`, `timeout`, `502`, or `503` strings
are recorded. Those candidates are deprioritized but remain eligible, so this is not a strict cooldown or block. In
Auto mode the app can move among configured server operators without a per-switch user
prompt, and it passes the same existing blob to candidate requests. This changes the remote trust boundary without an
explicit decision at each switch.

There is a callback attribution gap: the failure callback receives an error but no failing candidate URL, while the
closure records `activeServer` (the first ordered candidate). A backup-server error can therefore be recorded against
the first candidate. The client-info preflight is likewise performed only for the first ordered candidate. AltSideStore
also has selected error-string/code-based ADI Keychain purges; the shown paths do not clear its extra UserDefaults blob
copy. The write comment says that copy is for a later OTP refresh, but no read site was found in the pinned source
search, so actual post-2FA consumption is **Not found**, not established behavior. These policies differ from base
SideStore and should not be attributed upstream. Both checkouts share the same SideSign pin; this does not prove matching
live server responses.

A material edge case: both app providers and the SideSign CLI contain callbacks matching
SideSign.AnisetteError.outdatedV1Server, and SideSign defines a descriptive enum case. In the pinned SideSign source,
targeted searches found no construction/throw site for that case. RemoteAnisetteDataProvider does fall back from v3 to a
legacy v1 root GET, but that behavior does not itself throw outdatedV1Server. Therefore these callbacks exist, but
source does not establish that current pinned fetches can reach the optional outdated-server warning path. See §37 for
the cross-document correction.

## 27. Dependency provenance

| Evidence level               | Finding                                                                                                                                                                  |
|------------------------------|--------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| Source availability          | Full AnisetteKit source checkout is present at db8b41022697b6c19be8a5f01a1ce834145a2a26; license text and README are present.                                            |
| Declared package             | One library product named AnisetteKit; targets AnisetteKit, anisette_core, and AnisetteKitTests.                                                                         |
| SwiftPM dependencies         | None in AnisetteKit Package.swift. SideSign separately declares AnisetteKit and GSACryptoKit; its lockfile records pinned revisions.                                     |
| Native dependencies          | Darwin conditional Unicorn binaryTarget with URL/checksum; non-Darwin links library name unicorn. C++ standard is C++17. The caller must supply the named ADI libraries. |
| Native source and recipe      | AnisetteKit bridge/loader source is present. The pinned Unicorn source checkout includes build scripts and documents GPLv2; it is source/build-recipe evidence, not proof of the declared XCFramework’s contents. |
| Declared platform            | iOS 15 and macOS 12. README also claims tvOS/visionOS, which are not declared in the manifest.                                                                           |
| Verified build compatibility | Not verified; no build was run. A declared deployment target is not a successful build matrix.                                                                           |
| Artifact checksum evidence   | Manifest pins a Unicorn XCFramework archive URL and checksum. The archive was not downloaded and the checksum was not independently recomputed in this audit.            |
| Source-to-binary correspondence | Unresolved. The source checkout and recipe do not prove that the declared archive was built from that revision.                                                      |
| ADI shared-library provenance | `libstoreservicescore.so` and `libCoreADI.so` are external caller-supplied files; no implementations or binaries are present in AnisetteKit. SideSign ODA accepts a missing metadata digest and logs-but-continues on mismatch before checking only required filenames. |
| Runtime behavior             | Unverified. Apple provisioning, provider interoperability, and session validity were not exercised.                                                                      |

The pinned LICENSE file is AGPL-3.0 text. This audit records the license artifact only and does not give a legal
conclusion about combination, distribution, or obligations. Keep byStore’s existing AGPL notices and obtain
project-level license review before changing dependency/distribution plans.

## 28. byStore adoption decision

Option C is an app-owned boundary that can wrap A or B; it is not a recommendation to reimplement Anisette or ADI.

| Criterion | Direct AnisetteKit | SideSign integration | byStore abstraction |
|---|---|---|---|
| Implementation complexity | Medium for headers and local provider; still needs a separate authentication stack. | Lowest path to reuse of the existing provider/authentication flow; carries broader package coupling. | Small interface work, then adapters around the chosen implementation. |
| Native dependencies | Local ADI requires supplied libraries; Darwin target still declares Unicorn; host Native is default on macOS and Unicorn default on iOS. | Remote mode can avoid local ADI execution, but the Darwin AnisetteKit dependency still declares Unicorn; ODA/remoteODA also needs ADI libraries and artifact review. | No native dependency of its own; inherits only what a selected adapter requires. |
| Security control | Direct access to URL, provider, and blob policy, but caller must add endpoint/library integrity controls. | Existing validation and modes, but remote-server trust and optional ODA checksum behavior require review. | Best place to enforce provider allowlists, explicit trust choice, storage scope, and failure policy. |
| Maintenance | byStore owns compatibility around AnisetteKit and local artifact integration. | Reuses upstream protocol/auth code but tracks SideSign API, policy, and dependency changes. | Owns a stable app contract and adapters; avoid duplicating protocol implementations. |
| Testability | Provider protocol helps, but URLSession injection is absent in the inspected client. | Existing manager combines mode/cache/auth concerns; wrapper can isolate it. | Strongest app-level seam for fake providers, deterministic errors, cancellation and state tests. |
| Compatibility | Manifest declares iOS 15/macOS 12; build and current Apple-service behavior remain unverified. | Uses the same pinned AnisetteKit plus SideSign behavior and platform package graph. | Can gate platform/provider support explicitly and permit replacing incompatible adapters. |
| Recommended role | Optional local ADI implementation only after artifact, licensing, platform and runtime checks. | Reuse for compatible authentication/provider behavior after policy and license review. | **Use as the initial byStore boundary over a selected SideSign implementation.** |

**Initial recommendation:** define narrow byStore-owned Anisette and account-authentication interfaces, then adapt the
pinned SideSign flow if its licensing, compatibility and remote-provider policy fit the product. Make provider mode and
trust domain explicit; scope blob state to the intended account/device policy; validate required fields before auth;
classify acquisition separately from login/session results. Keep AnisetteKit’s local ADI path optional until its caller-
supplied library provenance, Unicorn artifact, platform builds and licensing are verified. Do not reimplement Apple SRP,
2FA, or native ADI without a demonstrated technical need.

Reuse SideSign’s authentication and validated Anisette model where appropriate. Wrap provider selection, persistence,
error classification and UI-facing state in byStore interfaces. Defer custom protocol crypto, custom ADI loaders, automatic
opaque library downloads and claims of session validity. Before release, validate platform builds, endpoint trust rules,
native artifact/library provenance, cancellation behavior and authorized end-to-end flows. This is a proposal based on
static evidence, not implemented functionality.

## 29. Recommended minimal architecture

**Proposed:** separate the following app responsibilities, each with explicit result/error states.

1. AnisetteProvider boundary: receives a stable device/account scope, returns validated header data plus optional
   updated ADI blob, and reports provider identity and acquisition time. A provider result should not itself mean
   authenticated.
2. AppleAuthenticationCoordinator: accepts credentials only from UI/secure input, invokes one reviewed authentication
   implementation, handles 2FA callbacks, and returns a typed session or challenge/error.
3. SessionStore: stores only required account/session data in Keychain, scopes it to the selected account, clears old
   account state on explicit account switch, and delegates validity to expiry plus server responses.
4. DeveloperPortal/account operations: obtain teams, certificates, device registration, App IDs and profiles after
   authentication.
5. SigningIdentityStore: treat a certificate and matching private key as one usable identity; account certificate
   presence alone is insufficient.
6. Installer and refresh coordinator: keep full IPA signing/install separate from provisioning-profile-only refresh.
   Device communication can sit behind the existing reviewed Minimuxer/IDevice boundary; LocalDevVPN remains an external
   app and must not be embedded as a VPN extension.

Start by wrapping a selected, pinned provider/auth implementation behind narrow protocols. Reuse SideSign where its
authentication behavior is acceptable; evaluate direct AnisetteKit only for its actual provisioning/provider role. Do
not start by writing a second Apple SRP/2FA stack merely to avoid importing a provider model. Keep remote and on-device
modes explicit in settings and logs, and do not transmit password/session credentials to an Anisette provider.

This recommendation is a proposed design, not implemented code. Required follow-up includes build/platform integration,
dependency/license review, endpoint allowlists, native artifact/library provenance, offline behavior, cancellation,
session expiration, and authorized end-to-end tests.

## 30. Authentication state machine

This is a **proposed** byStore product state model informed by the source distinction between provider acquisition,
account authentication, verification, and later portal work.

~~~mermaid
stateDiagram-v2
    [*] --> NoAccount
    NoAccount --> ProviderConfigurationRequired: Account sign-in requested
    ProviderConfigurationRequired --> AcquiringAnisette: Valid provider configured
    AcquiringAnisette --> AnisetteAcquisitionFailed: Timeout, provider or validation error
    AnisetteAcquisitionFailed --> AcquiringAnisette: User retries within bounded policy
    AnisetteAcquisitionFailed --> ProviderConfigurationRequired: Configuration change required
    AcquiringAnisette --> Authenticating: Usable Anisette result
    Authenticating --> AdditionalVerificationRequired: Apple challenge
    AdditionalVerificationRequired --> Authenticating: User submits valid code
    AdditionalVerificationRequired --> AuthenticationFailed: Cancel or attempt limit
    Authenticating --> AuthenticationFailed: Rejected credentials or protocol error
    Authenticating --> Authenticated: Session returned
    AuthenticationFailed --> Authenticating: User retries after review
    Authenticated --> SessionExpired: Expiry or server rejection
    SessionExpired --> ReauthenticationRequired: Protected operation requested
    ReauthenticationRequired --> AcquiringAnisette: User reauthenticates
    Authenticated --> NoAccount: User signs out or switches account
~~~

Provider configured/available, Anisette structurally valid, Apple authenticated, session locally unexpired, portal
request accepted, certificate identity usable, IPA installed, and profile refreshed are distinct statuses.

## 31. Failure recovery

| Failure                                          | Proposed handling                                                                                                             | Retry or user action                                                                       |
|--------------------------------------------------|-------------------------------------------------------------------------------------------------------------------------------|--------------------------------------------------------------------------------------------|
| Provider unavailable                             | Surface provider identity and safe diagnostic; keep sign-in incomplete. Try only a finite configured failover list.           | Bounded retry/backoff; allow explicit provider/config change.                              |
| Invalid provider configuration or missing library | Stop before use and identify the missing setting/library without logging contents.                                           | Correct configuration or verify/install an approved library source.                        |
| Malformed or missing fields                      | Reject before Apple authentication; do not silently fill security fields with placeholders.                                   | No blind retry; inspect provider/configuration.                                            |
| Potentially stale ADI/OTP                        | Mark freshness unknown. If Apple rejects, offer controlled reacquisition/reprovisioning and retry once where safe.            | Explicit bounded recovery; do not loop indefinitely.                                       |
| Persisted blob read/native rejection             | Preserve the original error; do not assume it is an Apple credential failure or silently reuse forever.                        | Caller-controlled invalidation and one bounded reprovision attempt after classification.   |
| Network timeout/TLS failure                      | Classify transport error separately from account rejection.                                                                   | Finite backoff for transient network failure; user action for trust/configuration failure. |
| Cancellation or cleanup failure                  | Return a cancelled/cleanup outcome where possible; release remote tasks and transient files with bounded cleanup.             | Caller may retry only after the prior operation is known quiescent; native execution is not cancellable today. |
| Apple rejects credentials/auth                   | Preserve precise typed reason without logging password; do not treat provider failure as credential failure.                  | User checks credentials/account state; no automatic credential replay loop.                |
| Additional verification                          | Preserve pending challenge, show callback UI, submit entered code securely, handle attempt limit.                             | User action required; cancel ends that auth attempt.                                       |
| Session expired/rejected                         | Invalidate that account session and request reauthentication.                                                                 | User-driven sign-in; no unbounded background login.                                        |
| Credentials unavailable                          | Keep account signed out or require user input; do not fall back to logging or insecure storage.                               | User action.                                                                               |
| Auth succeeds, certificate/profile/signing fails | Keep authenticated state distinct; report the failed later operation and retain the session only according to session policy. | Repair certificate/key/profile/device step; no unnecessary account reauthentication.       |
| Account switch                                   | Scope Anisette/session/cache to account/device; invalidate previous in-memory callbacks and state.                            | Confirmed user action and fresh scoped acquisition.                                        |

SideSign supplies examples of finite provider failover and typed auth errors; the proposed separation, freshness
recovery and retry limits above are byStore recommendations, not AnisetteKit guarantees.

## 32. Proposed test matrix

All cases are **not run**. Offline tests should use injected fake providers, URLProtocol/session abstractions if added,
and synthetic fixtures. Authorized live-account cases require explicit owner-controlled test credentials/device and are
outside this audit.

| Test                           | Objective / setup                                            | Expected behavior                                                                 | Component                 | Offline?              | Authorized live auth?                   | Status  |
|--------------------------------|--------------------------------------------------------------|-----------------------------------------------------------------------------------|---------------------------|-----------------------|-----------------------------------------|---------|
| Valid provider response        | Fake returns nonempty OTP/MID and valid blob                 | Headers map correctly; caller validation succeeds                                 | Provider adapter          | Yes                   | No                                      | Not run |
| Missing required fields        | Omit one response/header key                                 | Reject before auth with named missing field                                       | DTO / validator           | Yes                   | No                                      | Not run |
| Wrong field types              | Return arrays/numbers where strings expected                 | Parse/validation error, no crash                                                  | Parser / adapter          | Yes                   | No                                      | Not run |
| Empty values                   | Empty required strings                                       | Reject at caller validation                                                       | SideSign-style validator  | Yes                   | No                                      | Not run |
| Malformed plist/JSON           | Corrupt lookup, SPIM, PTM/TK or remote JSON fixtures         | Typed parse error, no partial success                                             | Anisette client / adapter | Yes                   | No                                      | Not run |
| Oversized response             | Fake body beyond chosen cap                                  | Abort before unbounded allocation/use                                             | HTTP client               | Yes                   | No                                      | Not run |
| HTTP errors                    | 3xx/4xx/5xx and non-HTTP response fixture                    | Preserve status/classification; no false success                                  | HTTP client               | Yes                   | No                                      | Not run |
| Timeout                        | Controlled delayed response                                  | Cancellation/timeout propagated distinctly                                        | HTTP client               | Yes                   | No                                      | Not run |
| TLS failure                    | Local test server with untrusted certificate                 | Secure transport fails closed                                                     | HTTP client               | Yes                   | No                                      | Not run |
| Cancellation                   | Cancel during lookup, WebSocket provisioning and native work | Network task stops; provider/native resources are cleaned or bounded              | Coordinator/providers     | Yes, with fakes       | No                                      | Not run |
| Concurrent same identifier     | Start overlapping empty-blob requests                        | Coalesce or safely serialize; no corrupt blob/rinfo state                         | Storage/coordinator       | Yes                   | No                                      | Not run |
| Provider switching             | Change remote/local adapter between runs                     | No cross-provider session/blob leakage; selection explicit                        | Provider manager          | Yes                   | No                                      | Not run |
| Stale data                     | Inject old blob and expired/mock response                    | Freshness unknown; controlled invalidation path, no silent success assumption     | Provider/auth coordinator | Yes with fake Apple   | No                                      | Not run |
| Repeated acquisition           | Call twice with persisted blob                               | No unnecessary provisioning; headers still generated; blob ownership stable       | Client/adapter            | Yes with fakes        | No                                      | Not run |
| Authentication rejection       | Fake Apple auth error                                        | Typed auth failure; Anisette success remains separate                             | Auth coordinator          | Yes with fake service | No                                      | Not run |
| 2FA                            | Fake challenge, success, rejection and attempt limit         | Challenge UI callback; bounded retry; no code logging                             | Auth coordinator/UI       | Yes with fixtures     | No for fake path; live validation later | Not run |
| Session expiration             | Expired, missing and server-rejected session                 | Locally expired session prompts reauth; nil expiry is not treated as server proof | Session store             | Yes                   | No                                      | Not run |
| Account switching              | Two synthetic identities and blobs                           | Account scoped state isolated and previous session invalidated                    | Session/provider stores   | Yes                   | No                                      | Not run |
| Auth then cert failure         | Auth succeeds; portal cert/key step fails                    | Keep auth success and provisioning failure distinct                               | Portal workflow           | Yes with mocks        | No                                      | Not run |
| End-to-end Apple compatibility | Authorized account and physical iOS device                   | Verify current Apple protocol, 2FA, session, portal operations                    | Full app                  | No                    | Yes                                     | Not run |

## 33. Confirmed findings

- The package is a combination of typed Anisette/header API, provider protocol, built-in local ADI providers, and Apple
  provisioning client.
- The public initializer selects NativeAnisetteDataProvider on macOS and UnicornAnisetteDataProvider elsewhere unless a
  provider is injected.
- Built-in local providers require caller-resolved ADI shared-library files. File validation checks existence, not
  provenance or integrity.
- Apple provisioning endpoints are contacted when the client needs a new ADI blob; “local” describes provider execution,
  not a completely offline first-run path.
- AnisetteKit does not implement Apple account credentials, SRP, 2FA UI, Developer Portal session management,
  certificates, signing, or install.
- SideSign uses GSACryptoKit separately for authentication cryptography and consumes AnisetteKit output.
- Disk blob freshness is not checked by AnisetteKit; returned header values are not validated for nonemptiness there.
- SideStore app code owns provider mode, server failover, blob persistence and UI callback selection.
- SideStore and AltSideStore use the same pinned SideSign revision, but app-level Anisette policy differs.
- SideSign’s 30-second remote cache key omits supplied headers and the existing blob; mutable manager state is marked
  `@unchecked Sendable` without a shared serialization boundary.
- AnisetteKit declares native cancel functions in C, but its Swift provider/client path does not invoke them. The
  macOS bridge has process-global mutable loaders without a mutex; Unicorn serializes each C entry but uses a
  process-global emulator.
- The Unicorn guest allocator is monotonic for the VM lifetime (`free` is a no-op); guest heap exhaustion is a
  source-supported resource risk, not a measured runtime failure.
- A direct low-level provider call with fewer than 16 identifier bytes reaches a C helper that reads 16 bytes; the
  public high-level UUID API supplies 16 bytes. This is a malformed-caller safety defect, not an exploit demonstration.
- AltSideStore's persisted 12-hour failure timestamps only deprioritize matching candidates; automatic mode can switch
  remote operators and the error callback may record a fallback failure against the first candidate.
- Its extra UserDefaults ADI blob copy has a source comment describing later OTP-refresh use, but no read site was found;
  shown Keychain purge paths leave that copy untouched.
- No source evidence in the pinned SideSign shows a throw site for outdatedV1Server despite matching app callbacks and a
  legacy v1 request fallback.

## 34. Inferences and unresolved questions

- Apple-side validity and lifetimes for OTP/MID, ADI blobs, and returned session tokens: **Unresolved** without
  authorized service behavior and current protocol documentation.
- Whether the pinned source successfully builds for each declared platform, and the exact shipped Unicorn/ADI binary
  provenance: **Unresolved**; no build/artifact inspection was performed.
- Whether remote Anisette service operators retain, inspect, or misuse data: **Unresolved**; remote server source and
  operation were not inspected.
- Whether Apple allows the exact default/static metadata constants in current flows: **Unresolved**.
- Whether a malicious plist-returned start/finish URL is reachable in a threat scenario and has practical impact:
  **Inferred risk surface**, not demonstrated exploit. Scheme/host restrictions are absent in this code path; platform
  URLSession policy remains applicable.
- Whether simultaneous provisioning requests corrupt real provider state: **Inferred race surface**, not
  runtime-demonstrated.
- Whether overlapping remote SideSign manager calls cause cache/mode races: **Inferred** from unsynchronized mutable
  `@unchecked Sendable` state; no runtime race was exercised.
- Whether the 512 MiB Unicorn heap is exhausted in ordinary use: **Unresolved**; source shows monotonic guest allocation,
  not the call frequency or threshold in the application.
- Whether AltSideStore's first-candidate failure attribution causes a user-visible bad ordering decision: **Inferred**;
  callback control flow is confirmed but live failover behavior was not exercised.
- Whether sessions missing expiration are accepted by Apple: **Unresolved**; local Session.isValid returns true when
  expiry is nil.
- Whether source-level behavior matches any released application binary: **Unresolved**.

## 35. Prioritized recommendations

### P0 — Required before adoption or release

1. Approve an explicit provider trust policy and endpoint allowlist/redirect policy before enabling remote acquisition;
   never send Apple passwords, 2FA codes, or account-session tokens to an Anisette provider.
2. Before distributing or relying on local ADI execution, establish source, digest, architecture, compatibility and
   license evidence for the exact Unicorn artifact and both ADI libraries. The current source checkout does not close
   this gate.
3. Keep Anisette acquisition, account authentication, session validity and signing identity as separate typed outcomes.
   Treat OTP/MID, identifiers and ADI blobs as sensitive; redact logs and scope persistent/cached state.

### P1 — Important implementation and validation work

1. Validate iOS/macOS package integration and actual authorized provider/authentication flows; declared platforms are
   not build/runtime evidence.
2. Add timeout/response limits, cancellation propagation, same-identifier provisioning serialization, native resource
   cleanup and a quiescence rule before retry.
3. Define blob invalidation/freshness and account/provider-switch behavior; address SideSign cache input omissions and
   AltSideStore-style failover attribution before adopting those policies.
4. Validate provider outputs and classify transport, provider, credential, 2FA, session, certificate, signing, install
   and refresh failures separately.
5. Test session persistence/expiry and account switching without logging secrets.

### P2 — Optional improvement or future investigation

- Add test-only URLSession injection and deterministic fake providers.
- Add redacted diagnostic event IDs and structured non-secret provider telemetry.
- Add static analysis for unchecked Sendable/native shared state and enforce 16-byte low-level identifier preconditions.

### Requires further validation

- Apple endpoint/schema compatibility, returned URL expectations and error semantics.
- Real-device behavior for ODA/unicorn and supported OS/architecture combinations.
- Remote provider data handling and server-side security controls.
- Current SideSign v1 fallback/warning behavior if product UI depends on it.

## 36. Source reference index

Paths are relative to this audit’s parent directory. Anchors indicate the important inspected ranges; links target the
local pinned checkout.

| Repository / file | Source anchors | Evidence covered |
|---|---|---|
| AnisetteKit manifest | [Package.swift](../../ref/sources/AnisetteKit/Package.swift#L1-L79) | Platforms, targets, Unicorn archive URL/checksum and linker edges. |
| AnisetteKit public client | [AnisetteClient.swift](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L15-L119), [storage and flow](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L121-L291), [HTTP/parsing](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L315-L390) | Public API, provider selection, state reuse, Apple provisioning and parsing. |
| AnisetteKit provider API | [AnisetteDataProvider.swift](../../ref/sources/AnisetteKit/Sources/AnisetteDataProvider.swift#L11-L128), [C ABI header](../../ref/sources/AnisetteKit/Native/include/anisette_core.h#L49-L125) | Provider hooks, synchronous wrappers, identifiers and declared cancellation functions. |
| AnisetteKit native bridges | [macOS bridge](../../ref/sources/AnisetteKit/Native/anisette_core_mac.cpp#L26-L328), [Unicorn bridge](../../ref/sources/AnisetteKit/Native/anisette_core_uc.cpp#L41-L410), [UUID helper](../../ref/sources/AnisetteKit/Native/anisette_base.cpp#L110-L120) | External ADI calls, global loader/VM state, cancellation and 16-byte UUID read. |
| AnisetteKit Unicorn allocator | [allocator declaration](../../ref/sources/AnisetteKit/Native/Loader/elf_loader_emulator.h#L33-L66), [allocator/free hooks](../../ref/sources/AnisetteKit/Native/Loader/elf_loader_emulator.cpp#L143-L156) | Guest heap allocation and no-op free behavior. |
| AnisetteKit models/errors/logging | [request headers](../../ref/sources/AnisetteKit/Sources/AnisetteRequestHeaders.swift#L11-L73), [DTO](../../ref/sources/AnisetteKit/Sources/AnisetteHeadersDTO.swift#L11-L90), [errors](../../ref/sources/AnisetteKit/Sources/AnisetteError.swift#L11-L41), [logging](../../ref/sources/AnisetteKit/Sources/AnisetteKitLogging.swift#L11-L85) | Header mapping, typed errors and logging behavior. |
| AnisetteKit tests | [AnisetteKitTests.swift](../../ref/sources/AnisetteKit/Tests/AnisetteKitTests/AnisetteKitTests.swift#L1-L135) | Test-only behavior including an online provisioning path; not run. |
| Unicorn source/build/license | [README](../../ref/sources/unicorn/README.md#L14-L41), [build script](../../ref/sources/unicorn/build_xcframework.sh#L13-L100), [COPYING](../../ref/sources/unicorn/COPYING) | Source and build recipe are present; README declares GPLv2; no artifact correspondence proven. |
| SideSign package graph | [Package.swift](../../ref/SideStore/Dependencies/SideSign/Package.swift#L32-L76), [Package.resolved](../../ref/SideStore/Dependencies/SideSign/Package.resolved#L1-L55) | Independent package declarations and exact dependency pins. |
| SideSign Anisette manager | [AnisetteDataManager.swift](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L351-L520), [ODA download/hash path](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L566-L678) | Validation, mode/cache logic, metadata, download and optional digest handling. |
| SideSign remote provider | [RemoteAnisetteDataProvider.swift](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/RemoteAnisetteDataProvider.swift#L53-L228) | HTTP fallback, WebSocket lifecycle and session registry. |
| SideSign authentication/session | [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L18-L222), [2FA](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L582-L925), [Session.swift](../../ref/SideStore/Dependencies/SideSign/Sources/Models/Session.swift#L11-L49), [GSACryptoKit SRP](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L1-L170) | Authentication boundary, challenges, session validity and separate SRP package. |
| SideStore provider/storage/auth | [AnisetteProvider.swift](../../ref/SideStore/SideStore/Core/Anisette/AnisetteProvider.swift#L12-L71), [OnDeviceAnisetteManager.swift](../../ref/SideStore/SideStore/Core/Anisette/OnDeviceAnisetteManager.swift#L13-L83), [Keychain.swift](../../ref/SideStore/AltStore/Core/Components/Keychain.swift#L35-L55), [SignInOperation.swift](../../ref/SideStore/SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift#L122-L172), [AuthManager.swift](../../ref/SideStore/SideStore/Core/Auth/AuthManager.swift#L99-L120) | Provider choice, file/Keychain state, initial acquisition and session reconstruction. |
| AltSideStore provider policy | [AnisetteProvider.swift](../../ref/AltSideStore/SideStore/Core/Anisette/AnisetteProvider.swift#L127-L185), [candidate/failover and blob paths](../../ref/AltSideStore/SideStore/Core/Anisette/AnisetteProvider.swift#L249-L386) | Persisted failure-window policy, metadata preflight, candidate failover, purging and extra blob copy. |
| SideSign outdatedV1 declaration and fallback | [AnisetteDataManager.swift](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L180-L230), [RemoteAnisetteDataProvider.swift](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/RemoteAnisetteDataProvider.swift#L53-L110) | Error/callback declarations and legacy fallback; no pinned throw/construction site found. |

## 37. Cross-document correction

The existing SIDESTORE.md Anisette narrative and error table had described an outdated-server warning as available from
the current provider call. The pinned source confirms app callbacks and the SideSign error enum, but no reachable throw
site; the remote provider’s v1 fallback is not that error. Both existing claims are now qualified. The AnisetteKit
dependency row and roadmap item in REF.md link to this completed static source audit and retain shipped-artifact/runtime
follow-up as open. The SideSign dependency-audit row now points to this source audit for provider storage, cancellation,
native memory/threading and trust findings, while keeping binary provenance and runtime validation open.

## 38. Validation record

Validation results are summarized in the completion report. Required checks covered main branch/HEAD, listed pins and
ref worktrees, ignored /ref/, staged state, source/manifests unchanged, local Markdown targets and source line anchors,
API/call-site coverage, Mermaid fence balance, and git diff --check. No build, test, network, Apple authentication, or
device operation was performed.

