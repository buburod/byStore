# ADI and Native Provider Libraries Audit

**Status:** Complete static source and integration audit at the pins in Section 3.  
**Scope:** Documentation only. This audit did not execute providers, contact Apple, authenticate, build, test, resolve
packages, download files, or use a device.

## 1. Executive Summary

**Confirmed:** AnisetteKit supplies the Swift API, the Apple provisioning HTTP sequence, C/C++ bridges, and two local
execution adapters. It does not contain the implementation behind the required ADI libraries. The names in its manifest
are `libstoreservicescore.so` and `libCoreADI.so`; callers must supply those files. The source checkout contains neither
library nor their
source. [AnisetteKit client](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L41-L109), [library names](../../ref/sources/AnisetteKit/Sources/Constants.swift#L44-L54)

**Confirmed:** On iOS, AnisetteKit selects an AArch64 Unicorn emulator by default. On macOS, it selects a custom
in-process ELF loader. Both call the external ADI functions. A separate remote adapter sends ADI inputs to a configured
service. “On device” therefore describes where the provider code runs, while `remoteODA` describes downloading native
libraries for local
execution. [Provider selection](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L71-L99), [native bridges](../../ref/sources/AnisetteKit/Native/anisette_core_uc.cpp#L41-L145), [macOS bridge](../../ref/sources/AnisetteKit/Native/anisette_core_mac.cpp#L26-L126), [SideSign modes](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L13-L17)

**Confirmed:** Fresh provisioning uses Apple lookup and start/finish endpoints, with the local or remote provider
transforming SPIM into CPIM and PTM/TK into an opaque `adi.pb` blob. Anisette headers are then generated from that blob.
Apple Account credentials and SRP are handled later by SideSign
authentication. [Provisioning flow](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L231-L290), [authentication input](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L18-L68)

**Confirmed:** SideStore keeps the stable identifier and base64 ADI blob in shared Keychain keys; its logout path
preserves the blob by default and does not clear the identifier. AltSideStore forces remote anisette, defaults Auto
failover on, and writes an additional blob copy to UserDefaults. Neither implementation scopes these values to an Apple
account and provider
pair. [Keychain](../../ref/SideStore/AltStore/Core/Components/Keychain.swift#L43-L83), [logout](../../ref/SideStore/AltStore/Core/Components/Keychain.swift#L151-L169), [AltSideStore provider](../../ref/AltSideStore/SideStore/Core/Anisette/AnisetteProvider.swift#L159-L185)

**Security finding:** ODA metadata can select a URL or inline archive and optionally supply a SHA-256 string. A digest
mismatch is logged and extraction proceeds. The ZIP extractor passes archive paths into output paths without a
root-containment check; the extracted files are then eligible for native loading. This is a source-level supply-chain
and archive-path risk; exploitation was not
tested. [ODA metadata and extraction](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L19-L74), [hash and extraction](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L612-L656), [ZIP path handling](../../ref/SideStore/Dependencies/SideSign/Sources/Archiver/FileManagerZip.swift#L21-L72)

**Recommendation — Proposed:** Keep a provider interface in byStore, ship the first release with explicit
remote-provider selection only, and add a reviewed local adapter later if required. Do not silently fail over between
operators. Before local execution, establish binary provenance, fail-closed integrity checks, safe extraction,
licensing, architecture compatibility, cancellation, and resource bounds. Remote operation remains a trust decision
because the provider receives a stable identifier, ADI blob, and provisioning messages.

## 2. Audit Scope and Methodology

The investigation was limited to local source and repository configuration at the exact pins in Section 3. It read the
required existing audits: `docs/REF.md`, `docs/ref/SIDESTORE.md`, `docs/ref/SIDESIGN.md`, `docs/ref/ANISSETTEKIT.md`,
and `docs/ref/GSACRYPTOKIT.md`, plus relevant sections of `docs/ref/CODESIGNKIT.md`, `docs/ref/MINIMUXER.md`, and
`docs/ref/IDEVICE.md`. Existing audit statements were used as leads and independently checked against pinned source. No
existing audit file was edited.

Searches and line-numbered inspection followed the path from app configuration through SideSign and AnisetteKit into the
C ABI, C++ loaders, and Unicorn integration. Repository manifests, licenses, `.gitmodules`, local artifact presence, and
the nested Unicorn documentation checkout were inspected. REA analysis tools were not connected in this session; no
tooling was installed or fetched.

The review did not inspect or execute released `.so` binaries, the referenced Unicorn XCFramework, live ODA metadata,
remote provider server implementations, or Apple services. Source establishes wrapper behavior only; unavailable binary
internals and runtime compatibility remain unresolved.

## 3. Repository Pins and Integrity

The main checkout is on `dev` at `e55d253d374bddfa5a2c0612178e79d9a621dee3`. The required reference revisions match
exactly. All listed reference worktrees reported no changes. The SideSign submodule used beneath AltSideStore is the
same commit as SideStore’s. `/ref/` is ignored by the main repository (`.gitignore:2`).

| Component                       | Path                                                    | Expected and observed HEAD                 | Working tree |
|---------------------------------|---------------------------------------------------------|--------------------------------------------|--------------|
| SideStore                       | `ref/SideStore`                                         | `cd260851ae99bf1fc946b123db24e89c8cd21dc6` | clean        |
| AltSideStore                    | `ref/AltSideStore`                                      | `b71105e804ee3184ed840be27d7664a327cb989e` | clean        |
| SideSign under SideStore        | `ref/SideStore/Dependencies/SideSign`                   | `752d1ef602aa792a432ffa1e71646dc1ecf7363c` | clean        |
| SideSign under AltSideStore     | `ref/AltSideStore/Dependencies/SideSign`                | `752d1ef602aa792a432ffa1e71646dc1ecf7363c` | clean        |
| AnisetteKit                     | `ref/sources/AnisetteKit`                               | `db8b41022697b6c19be8a5f01a1ce834145a2a26` | clean        |
| GSACryptoKit                    | `ref/sources/GSACryptoKit`                              | `eae2590eaf17fe98ce9c76b3ec2bd42b780eb123` | clean        |
| Unicorn                         | `ref/sources/unicorn`                                   | `a53ddc9ac6d65b24936d4a37917333fcd816cfd0` | clean        |
| swift-crypto                    | `ref/sources/swift-crypto`                              | `bb4ba815dab96d4edc1e0b86d7b9acf9ff973a84` | clean        |
| Unicorn documentation submodule | `ref/sources/unicorn/docs/Unicorn_Engine_Documentation` | `db5434ad4e40c6657766aa6a54eafd92af38192e` | clean        |

The AnisetteKit manifest selects a remote Unicorn XCFramework release URL and records a checksum, but that archive was
not present in the inspected source tree. The checksum is a package-fetch constraint; it does not by itself establish
who built the artifact or that it corresponds to the pinned Unicorn
source. [AnisetteKit manifest](../../ref/sources/AnisetteKit/Package.swift#L12-L30)

## 4. Evidence Classification

- **Confirmed:** Directly visible in inspected source, manifests, or repository state.
- **Inferred:** A reasonable consequence of confirmed behavior, not demonstrated by execution.
- **Not found:** A bounded search of the named pinned scope found no implementation or call site.
- **Unresolved:** Requires unavailable artifacts, runtime behavior, service responses, or legal evidence.
- **Proposed:** A byStore design or recovery recommendation, not existing behavior.

No static finding below is presented as a reproduced exploit, successful Apple authentication, valid signing
authorization, or proof of released-binary behavior.

## 5. ADI Ecosystem Overview

ADI state is an opaque blob passed between an application, AnisetteKit/SideSign, and a local or remote provider. The
visible native bridge names exported entry points, but the actual ADI code is external. SideSign owns provider modes and
remote ODA archive acquisition; the app chooses policy and persists returned state. GSACryptoKit is used later for SRP
and authentication cryptography, not for ADI
provisioning. [Native symbol declarations](../../ref/sources/AnisetteKit/Native/anisette_base.h#L175-L200), [SideSign package graph](../../ref/SideStore/Dependencies/SideSign/Package.swift#L32-L56), [authentication source](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L18-L68)

```mermaid
flowchart LR
    App[SideStore or AltSideStore]
    Store[Keychain and provider configuration]
    Sign[SideSign mode selection, cache, validation]
    Kit[AnisetteKit Swift orchestration]
    Local[Unicorn or custom macOS ELF loader]
    Native[External ADI .so files]
    Remote[Configured remote anisette operator]
    Apple[Apple lookup and provisioning endpoints]
    Auth[SideSign authentication and GSACryptoKit]
    App --> Store
    App --> Sign
    Sign --> Kit
    Kit --> Local
    Local --> Native
    Kit --> Apple
    Kit --> Remote
    Remote --> Kit
    Kit --> App
    App --> Auth
    Auth --> Apple

    subgraph AppBoundary[Application process and app storage]
        App
        Store
        Sign
        Kit
        Local
    end
    subgraph ExternalTrust[External trust boundaries]
        Native
        Remote
        Apple
    end
```

The diagram shows logical boundaries. In the local case the .so code runs through a loader inside the application
process; the diagram does not imply process isolation.

## 6. Component and Dependency Inventory

| Component                              | Responsibility and implementation                                                                               | Input and output                                                                 | State and trust boundary                                                                | Source / availability                                                                                                                                                                                                                   | Role                                      |
|----------------------------------------|-----------------------------------------------------------------------------------------------------------------|----------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|-------------------------------------------|
| SideStore app                          | Swift configuration, chooses remote or on-device path, obtains identifier/blob, persists a new blob             | Provider result becomes ALTAnisetteData and optionally a new blob                | Keychain identifier/blob; configured server list and local files                        | [Provider](../../ref/SideStore/SideStore/Core/Anisette/AnisetteProvider.swift#L12-L70), [on-device manager](../../ref/SideStore/SideStore/Core/Anisette/OnDeviceAnisetteManager.swift#L13-L83)                                          | App policy                                |
| AltSideStore app                       | Swift remote-only policy with server candidate ordering and failover                                            | Remote anisette data and optional updated blob                                   | Same Keychain state plus UserDefaults cache copy; several remote operators may be tried | [Alt provider](../../ref/AltSideStore/SideStore/Core/Anisette/AnisetteProvider.swift#L94-L185), [fetch and persistence](../../ref/AltSideStore/SideStore/Core/Anisette/AnisetteProvider.swift#L249-L385)                                | App policy                                |
| SideSign Anisette manager              | Swift mode selection, response validation, remote cache, failover, ODA metadata/archive handling                | AnisetteData, optional newAdiBlob                                                | In-memory manager state; app-selected URLs; downloaded library files                    | [Modes and manager](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L13-L17), [fetch and failover](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L414-L550) | Orchestration                             |
| AnisetteKit                            | Swift header construction and Apple provisioning requests                                                       | UUID, header configuration, optional blob; returns headers and optional new blob | Provisioning directory and cached routing info                                          | [Client API and storage](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L15-L25), [flow](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L134-L229)                                                              | Orchestration                             |
| anisette_core                          | C/C++ ABI bridge, symbol lookup, buffer conversion, ELF loading                                                 | Identifier, blob, SPIM, PTM/TK; returns JSON, CPIM/session, blob or error        | Shared process globals; caller-controlled library and provisioning paths                | [C interface](../../ref/sources/AnisetteKit/Native/include/anisette_core.h#L18-L125), [symbol table](../../ref/sources/AnisetteKit/Native/anisette_base.h#L175-L200)                                                                    | Native adapter                            |
| Unicorn                                | ARM64 CPU emulator linked by the AnisetteKit native target on non-Darwin builds, with Darwin XCFramework target | Emulates loaded ELF instructions                                                 | VM and guest memory managed by AnisetteKit bridge                                       | [Manifest](../../ref/sources/AnisetteKit/Package.swift#L12-L30), [emulator creation](../../ref/sources/AnisetteKit/Native/Loader/elf_loader_emulator.cpp#L161-L203)                                                                     | Execution engine, not ADI                 |
| External ADI libraries                 | Actual calls for OTP/MID, provisioning start/end, and provider file/state operations                            | Opaque provider-defined data and integer/session results                         | Unavailable native artifacts and their operator/source                                  | [Required names](../../ref/sources/AnisetteKit/Sources/Constants.swift#L44-L54), [bridge call signatures](../../ref/sources/AnisetteKit/Native/anisette_base.h#L175-L200)                                                               | ADI implementation; internals unavailable |
| Remote provider                        | Remote response and provisioning protocol implemented by SideSign client                                        | Identifier/blob, SPIM and PTM/TK; returns headers, CPIM and blob                 | Third-party server selected by URL; URLSession and WebSocket                            | [Remote provider](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/RemoteAnisetteDataProvider.swift#L53-L201)                                                                                                                 | Optional provider                         |
| GSACryptoKit / SideSign authentication | SRP and higher-level Apple Account authentication, 2FA, token handling                                          | Apple ID/password, already-created anisette data; returns authentication session | Apple endpoints and account session state                                               | [Authentication entry](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L18-L68), [GSACryptoKit](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L1-L170)                                  | Downstream consumer                       |

The native bridges and loaders reveal how the wrappers call binaries. They do not reveal the ADI algorithms or prove the
external libraries’ origin.

## 7. Native Library Identification

| Library                 | Expected format / architecture                                                                    | Path selection and loading                                                                                                           | Present source or bytes                                      | Confirmed capabilities                                                                       |
|-------------------------|---------------------------------------------------------------------------------------------------|--------------------------------------------------------------------------------------------------------------------------------------|--------------------------------------------------------------|----------------------------------------------------------------------------------------------|
| libstoreservicescore.so | README describes Linux AArch64 ELF; the host loader checks ELF magic and e_machine == 183 (ARM64) | Directory supplied by libraryDirectoryResolver; appended to the fixed filename; loaded by the emulator ELF loader or macOS ElfLoader | Not found in AnisetteKit tree; no source or binary inspected | Wrapper resolves ADI symbols across this and its sibling library                             |
| libCoreADI.so           | Same expected Linux AArch64 ELF format                                                            | Same caller-supplied directory; loaded alongside the first library                                                                   | Not found in AnisetteKit tree; no source or binary inspected | Wrapper expects ADI load, ID/path, OTP, provisioning start/end, destroy, and dispose symbols |

The names and expected architecture come from wrapper constants, loader checks, and README claims. The contents,
dependencies (DT_NEEDED), ABI stability, symbol implementation, version, vendor, and licensing of the actual .so files
are **Unresolved**. Do not infer their internals from symbol
names. [README platform claims](../../ref/sources/AnisetteKit/README.md#L9-L34), [host ELF check](../../ref/sources/AnisetteKit/Native/Loader/elf_loader_host.cpp#L446-L458), [native symbol names](../../ref/sources/AnisetteKit/Native/anisette_base.h#L175-L200)

## 8. Native Library Origins and Provenance

**Confirmed:** AnisetteKit requires a caller resolver for local providers. Its initializer verifies that the directory
exists and that the two required paths exist; it does not verify file type, architecture, digest, signature, provenance,
or library version. [Resolver and validation](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L41-L109)

**Confirmed:** SideSign can fetch ODA metadata from an app-selected server source and, when absent, an app-configured
fallback. The metadata schema has a URL or inline base64 payload and optional checksum aliases. It has no version field
in the inspected ODAInfo
model. [ODA metadata type](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L19-L74), [SideStore defaults](../../ref/SideStore/SideStore/AppConstants.swift#L64-L105)

**Not found:** In the inspected acquisition path, no signed metadata format, pinned signing key, signature check, origin
allowlist, library version comparison, or archive provenance record is implemented. A checksum supplied by the same
metadata source is not an independent signature.

**Unresolved:** The upstream publisher, exact build process, release-to-source correspondence, binary contents,
maintenance policy, and redistribution rights for the downloaded ADI libraries are not established by these checkouts.
The Unicorn SwiftPM checksum likewise does not establish the XCFramework’s build provenance.

## 9. Provider Metadata and Archive Acquisition

SideStore’s on-device manager picks a user-configured metadata source or https://servers.sidestore.io/servers.json and
supplies https://zzz.haus/oda.json as the fallback. SideSign decodes direct ODA metadata, an oda path relative to the
source, or a fallback URL. It accepts inline base64 or downloads the configured URL with URLSession; the decoder
recognizes http:// as well as https://. No request-specific timeout, response-size cap, signature check, or scheme
allowlist appears in this
path. [SideStore metadata selection](../../ref/SideStore/SideStore/Core/Anisette/OnDeviceAnisetteManager.swift#L61-L74), [default metadata URLs](../../ref/SideStore/SideStore/AppConstants.swift#L64-L105), [metadata resolution](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L552-L609), [archive payload resolution](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L658-L678)

```mermaid
flowchart TD
    AppConfig[App-selected metadata source]
    ServerList[Fetch JSON server list]
    ODA[Decode ODA URL or inline payload]
    Download[URLSession download or base64 decode]
    Hash{Optional SHA-256 supplied?}
    Match{Digest matches?}
    Extract[Extract ZIP into library directory]
    Presence[Check required filenames exist]
    Cache[Cache paths if files exist]
    Load[Create AnisetteClient with library resolver]
    Execute[Load and execute ELF provider]
    AppConfig --> ServerList --> ODA --> Download --> Hash
    Hash -->|missing or empty| Extract
    Hash -->|present| Match
    Match -->|yes| Extract
    Match -->|no: log and continue| Extract
    Extract --> Presence --> Load --> Execute
    Cache --> Load
```

The diagram reflects the pinned implementation. An existing cache containing both expected filenames skips metadata
fetch and checksum verification; the current files are not rehashed on each provider
construction. [Cache shortcut](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L680-L712)

## 10. Archive Integrity and Loading

| Case                                                       | Observed behavior                                                                                                                                                   |
|------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| Checksum missing or empty                                  | Hash verification is skipped; archive extraction continues.                                                                                                         |
| Checksum malformed                                         | It is treated as a string and compared case-insensitively with the computed hex digest. It therefore follows the mismatch path; no checksum-format error is raised. |
| Checksum mismatch                                          | A debug message says “Proceeding with extraction”; the code does not throw sha256Mismatch at this point.                                                            |
| Hash calculation                                           | Uses Crypto.SHA256.hash(data:) over the downloaded bytes; no hash-calculation error branch is present.                                                              |
| Download failure or non-success HTTP response              | Throws downloadFailed or the underlying URLSession error before extraction.                                                                                         |
| ZIP open, parse, decompression, write, or extraction error | Propagates an archive/file error; required-filename validation occurs after extraction.                                                                             |
| Library load failure                                       | The C/C++ wrapper returns loader/symbol error JSON or an error code; the Swift adapter converts those to typed errors.                                              |
| Cached files already present                               | Required filenames alone satisfy readiness; cached bytes are not revalidated by this setup path.                                                                    |

Sources: [Hash and extraction](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L612-L656), [cache check](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L680-L712), [ZIP extraction](../../ref/SideStore/Dependencies/SideSign/Sources/Archiver/FileManagerZip.swift#L21-L72), [provider errors](../../ref/sources/AnisetteKit/Sources/AnisetteDataProvider.swift#L22-L71)

**Confirmed risk condition:** The archive central-directory filename is passed to directoryURL.appendingPathComponent
(name) and then written; no canonicalized containment check is visible. Uncompressed bytes are allocated from the
archive’s declared uncompressedSize without a resource policy. These are source-level path and resource risks, not
demonstrated exploit
results. [Output path](../../ref/SideStore/Dependencies/SideSign/Sources/Archiver/FileManagerZip.swift#L26-L60), [archive filename parsing](../../ref/SideStore/Dependencies/SideSign/Sources/Archiver/Archive.swift#L295-L323), [decompression allocation](../../ref/SideStore/Dependencies/SideSign/Sources/Archiver/Archive.swift#L173-L244)

## 11. Native Execution Architecture

The public flow is AnisetteClient.getAnisetteData → fetchHeaders → resolveProvisioningBlob → AnisetteDataProvider
methods. Local Swift providers call the C ABI (get_anisette_headers_uc, start_provision_uc, end_provision_uc; or _c
variants), parse JSON, and free returned C strings. The C++ bridge initializes the loader, resolves the fixed obfuscated
symbol names, marshals arguments, and maps results to JSON/error
codes. [Client flow](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L112-L169), [provider protocol and adapters](../../ref/sources/AnisetteKit/Sources/AnisetteDataProvider.swift#L13-L127), [C ABI](../../ref/sources/AnisetteKit/Native/include/anisette_core.h#L49-L125)

```mermaid
flowchart LR
    Swift[AnisetteClient]
    Resolve[resolveProvisioningBlob]
    Protocol[AnisetteDataProvider]
    UC[UnicornAnisetteDataProvider]
    Native[NativeAnisetteDataProvider on macOS]
    Remote[RemoteAnisetteDataProvider]
    CUC[anisette_core UC C ABI]
    CMac[anisette_core macOS C ABI]
    HTTP[Apple HTTP provisioning]
    ELF[ELF loader and external .so]
    Server[Remote provider service]
    Swift --> Resolve --> Protocol
    Protocol --> UC --> CUC --> ELF
    Protocol --> Native --> CMac --> ELF
    Protocol --> Remote --> Server
    Resolve --> HTTP
    Server --> Remote
    ELF --> UC
    ELF --> Native
```

The wrapper formats identifiers, loads the libraries, sets provisioning paths and an Android ID, invokes named entry
points, and copies results across the C/Swift boundary. The native ADIDispose function pointer is declared, but no
invocation was found in the inspected bridge path; ownership and cleanup contracts for buffers returned by the external
libraries remain
unresolved. [Native typedefs and symbols](../../ref/sources/AnisetteKit/Native/anisette_base.h#L175-L200), [macOS bridge](../../ref/sources/AnisetteKit/Native/anisette_core_mac.cpp#L26-L126), [Unicorn bridge](../../ref/sources/AnisetteKit/Native/anisette_core_uc.cpp#L41-L145)

## 12. Unicorn Emulation

**Confirmed:** EmulatorVM opens UC_ARCH_ARM64, maps a 512 MiB guest heap, a 16 MiB stack, import stubs, and an error
page. PageAllocator advances a bump offset and aborts when the range is exhausted. free is a no-op; realloc allocates
new guest memory and copies
bytes. [Memory layout and VM](../../ref/sources/AnisetteKit/Native/Loader/elf_loader_emulator.h#L33-L105), [allocator and construction](../../ref/sources/AnisetteKit/Native/Loader/elf_loader_emulator.cpp#L143-L203), [realloc/free hooks](../../ref/sources/AnisetteKit/Native/Loader/elf_loader_emulator.cpp#L265-L281)

The Unicorn bridge stores a process-global VM and serializes its exported provider calls with g_vm_mutex. The VM is
initialized once and no deletion path was found in this wrapper; its destructor closes Unicorn if called. This
establishes serialized calls through these bridge entry points, not support for parallel independent guest
sessions. [Global VM and setup](../../ref/sources/AnisetteKit/Native/anisette_core_uc.cpp#L41-L80), [mutexed methods](../../ref/sources/AnisetteKit/Native/anisette_core_uc.cpp#L149-L166), [VM destructor](../../ref/sources/AnisetteKit/Native/Loader/elf_loader_emulator.cpp#L198-L203)

run_vm_procedure is called with default timeout_us = 0 and max_count = 0; the pinned Unicorn header states zero means no
time limit and no instruction-count limit. The native cancellation functions can destroy a provisioning session, but
AnisetteKit’s Swift provider protocol exposes no cancellation method and does not call them. An in-flight native call
therefore has no Swift cancellation route in this
path. [Call defaults](../../ref/sources/AnisetteKit/Native/Loader/elf_loader_emulator.h#L117-L122), [emulator call](../../ref/sources/AnisetteKit/Native/Loader/elf_loader_emulator.cpp#L1241-L1300), [Unicorn API contract](../../ref/sources/unicorn/include/unicorn/unicorn.h#L1031-L1048), [C cancellation declarations](../../ref/sources/AnisetteKit/Native/include/anisette_core.h#L83-L125), [Swift provider protocol](../../ref/sources/AnisetteKit/Sources/AnisetteDataProvider.swift#L13-L18)

The emulator supplies host callbacks for file operations such as open, read, write, mkdir, chmod, lstat, and fstat. The
guest is instruction-emulated, but the wrapper is not a separate OS process or a complete filesystem sandbox. Source
alone does not show whether the unavailable provider exercises each
callback. [Import router](../../ref/sources/AnisetteKit/Native/Loader/elf_loader_emulator.cpp#L885-L950), [host open callback](../../ref/sources/AnisetteKit/Native/Loader/elf_loader_emulator.cpp#L449-L476)

## 13. Fresh ADI Provisioning

The confirmed sequence begins when memory (existingBlob:) is absent or empty, or disk adi.pb does not exist. AnisetteKit
obtains Apple’s provisioning URLs, requests SPIM, calls the selected provider, forwards CPIM to Apple, sends PTM/TK to
the provider, then retains the returned blob and routing information. The device/account credentials are not arguments
to this provisioning
flow. [Blob selection](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L171-L215), [full flow](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L231-L290)

```mermaid
sequenceDiagram
    participant App
    participant AK as AnisetteKit
    participant Apple
    participant P as Local or remote provider
    participant Disk as Provisioning directory
    App ->> AK: getAnisetteData(identifier, empty state)
    AK ->> Apple: GET lookup with device/client headers
    Apple -->> AK: midStartProvisioning and midFinishProvisioning URLs
    AK ->> Apple: POST plist start request
    Apple -->> AK: SPIM and optional routing info
    AK ->> P: startProvision(identifier, SPIM)
    P -->> AK: CPIM and session
    AK ->> Apple: POST plist containing base64 CPIM
    Apple -->> AK: PTM, TK and optional routing info
    AK ->> P: endProvision(session, PTM, TK)
    P -->> AK: opaque adi.pb
    AK ->> P: getAnisetteHeaders(identifier, adi.pb)
    P -->> AK: OTP and MID
    AK ->> Disk: Write temporary provider files; return blob for app persistence
  AK-->>App: anisette headers and optional new blob
```

| Request                       | Destination and method                                                                  | Payload / response                                                                                        | Error and retry behavior                                                                         |
|-------------------------------|-----------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------|--------------------------------------------------------------------------------------------------|
| Lookup                        | Configurable lookup URL, default https://gsa.apple.com/grandslam/GsService2/lookup; GET | Device/client anisette headers; plist returns start and finish URLs                                       | Requires HTTP 200 and parseable URLs; no explicit retry or request-specific timeout in this path |
| Start                         | Lookup-provided URL; POST                                                               | XML plist with empty Header and Request; response Response.spim base64 plus optional routing info         | HTTP status or malformed plist becomes a typed error; no explicit retry                          |
| Finish                        | Lookup-provided URL; POST                                                               | XML plist containing base64 cpim; response Response.ptm and Response.tk base64 plus optional routing info | HTTP status or malformed response becomes a typed error; no explicit retry                       |
| Remote provider header call   | Configured provider /v3/get_headers; POST JSON, then root GET fallback                  | Identifier as hex, blob as base64; JSON anisette fields                                                   | POST failures commonly fall back to root GET; explicit 15-second timeout for these HTTP requests |
| Remote provisioning start/end | Configured provider /v3/provisioning_session; WebSocket                                 | Identifier, SPIM, then PTM/TK; returns CPIM/session and adi_pb                                            | Protocol errors are typed; no explicit WebSocket timeout shown                                   |

The endpoint, HTTP methods, plist/JSON shapes, required HTTP 200 checks, and header construction are
in [AnisetteClient](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L231-L390). Remote transport is
in [RemoteAnisetteDataProvider](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/RemoteAnisetteDataProvider.swift#L53-L201).
There is no explicit retry loop for Apple provisioning in AnisetteKit.

## 14. Existing ADI State Reuse

For disk storage, existence of adi.pb is the reuse test; if present, its bytes are read and passed to the provider
without empty, format, age, expiration, account, provider, or library-version checks. A failed read throws. Disk writes
use Data.write (to:) without an explicit atomic option. For memory storage, a nonempty supplied blob is reused; nil or
empty data triggers new
provisioning. [Reuse/write behavior](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L171-L215)

SideStore decodes the Keychain base64 blob and ignores an empty decoded value before calling SideSign; SideSign passes
it through memory (existingBlob:). On a successful call, the app stores a returned fresh blob. AltSideStore decodes the
same shared blob and stores a new blob in Keychain plus a duplicate UserDefaults
value. [SideStore reuse](../../ref/SideStore/SideStore/Core/Anisette/OnDeviceAnisetteManager.swift#L46-L83), [SideSign memory mode](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L436-L458), [Alt blob handling](../../ref/AltSideStore/SideStore/Core/Anisette/AnisetteProvider.swift#L310-L379)

```mermaid
sequenceDiagram
    participant App
    participant Keychain
    participant SD as SideSign
    participant AK as AnisetteKit
    participant P as Selected provider
    App ->> Keychain: Read base64 adi.pb and stable identifier
    App ->> SD: fetchAnisetteData(identifier, existing blob)
    SD ->> AK: getAnisetteData with memory(existingBlob)
    AK ->> P: getAnisetteHeaders(identifier, adi.pb)
    P -->> AK: OTP and MID
    AK -->> SD: headers, no new blob
    SD -->> App: validated AnisetteData
    App -->> Keychain: No blob replacement unless a new blob was returned
```

A disk adi.pb that exists but is zero bytes is passed to the provider. In memory mode an empty blob is treated as
missing. These are distinct paths. The cleanup closure removes temporary provider-side adi.pb, rinfo, and the
per-identifier directory for memory storage, but fetchHeaders installs its defer only after resolveProvisioningBlob
returns. If provisioning throws, that cleanup closure is not
reached. [Cleanup and disk/memory branches](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L140-L215)

## 15. Provisioning State Format and Ownership

adi.pb is treated as opaque Data; the inspected wrapper does not parse a schema. rinfo is a separate routing value,
cached by UUID in memory and optionally written under a lowercased UUID directory. External provider C++ code
temporarily writes adi.pb for the external function and removes it on some completion
paths. [Opaque blob and paths](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L171-L229), [routing storage](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L282-L290), [native file use](../../ref/sources/AnisetteKit/Native/anisette_core_mac.cpp#L131-L154)

No local version, expiration, account identifier, provider identifier, or library-build identifier is stored alongside
the blob in the inspected implementation. SideStore’s keychain stores one identifier and one blob under fixed keys;
SideSign remote cache keys only server URL, identifier, and timestamp, not headers or blob
content. [Keychain keys](../../ref/SideStore/AltStore/Core/Components/Keychain.swift#L75-L83), [remote cache fields and key](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L247-L255), [cache check](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L425-L455)

**Unresolved:** Apple acceptance, freshness requirements, blob portability, binding to account/device/provider, and
invalidation rules cannot be established from static wrapper code.

## 16. Sensitive Data and Privacy

| Data                                          | Observed use or boundary                                                                           | Handling note                                                                                |
|-----------------------------------------------|----------------------------------------------------------------------------------------------------|----------------------------------------------------------------------------------------------|
| Stable identifier                             | Passed to local provider; sent as hex to remote provider; used as local provisioning directory key | Persistent and correlatable; avoid logging and scope to provider/account policy              |
| adi.pb                                        | Passed to local provider; sent base64 to remote /v3/get_headers; returned from remote provisioning | Treat as sensitive opaque state; operator retention is unknown                               |
| SPIM, CPIM, PTM, TK                           | Exchanged among app, Apple, and remote provider during remote provisioning                         | Remote operator sees identifier and provisioning messages; retention/use is unknown          |
| OTP/MID and other anisette headers            | Generated by provider and consumed in Apple auth/2FA requests                                      | Short-lived or validity semantics are not established here; redact all values                |
| Apple ID/password, account tokens, 2FA values | Used in later SideSign authentication, outside the provider protocol                               | The inspected remote anisette client does not add these credentials to its provider messages |

The remote provider protocol contains no provider authentication header in the inspected requests. HTTPS/WSS depends on
the configured URL: the code maps http to ws, while other schemes are changed to wss; it does not require a secure
scheme before the HTTP headers request. Do not infer that operators retain data or misuse
it. [Remote HTTP payload](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/RemoteAnisetteDataProvider.swift#L53-L106), [WebSocket provisioning payload](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/RemoteAnisetteDataProvider.swift#L108-L201)

The SideStore Keychain service uses afterFirstUnlock and synchronizable (true). Account export includes the identifier
and ADI blob in an encrypted account payload; import restores them. These choices make state portable across account
export and potentially synchronized Keychain
contexts. [Keychain configuration and keys](../../ref/SideStore/AltStore/Core/Components/Keychain.swift#L43-L83), [account export](../../ref/SideStore/SideStore/Utils/importexport/ImportExport.swift#L66-L88), [account import](../../ref/SideStore/SideStore/Utils/importexport/ImportExport.swift#L116-L130)

## 17. Local Provider Architecture

SideSign’s localODA mode loads already-present libraries. Its remoteODA mode obtains metadata and downloads/extracts
libraries when required files are absent, then constructs an AnisetteKit client. Both local modes invoke local native
wrappers. For iOS, the default AnisetteKit provider is Unicorn; for macOS, it is the custom native ELF
loader. [Mode dispatch](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L473-L505), [platform provider selection](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L71-L99)

The macOS adapter maps ELF segments with mmap, resolves symbols and relocations, and calls function pointers. Its loader
explicitly checks ARM64 machine ID. The README also claims macOS x86_64 support, but the inspected host loader has no
evident x86_64 translation path; this code/documentation discrepancy is **Unresolved** without a build and
runtime. [macOS bridge](../../ref/sources/AnisetteKit/Native/anisette_core_mac.cpp#L26-L126), [ELF mapping](../../ref/sources/AnisetteKit/Native/Loader/elf_loader_host.cpp#L423-L510), [architecture check](../../ref/sources/AnisetteKit/Native/Loader/elf_loader_host.cpp#L446-L458), [README table](../../ref/sources/AnisetteKit/README.md#L26-L34)

## 18. Remote Provider Architecture

The SideSign remote adapter implements the same provider protocol without local libraries. For an existing blob, it
POSTs identifier and adi_pb to /v3/get_headers; if the request/response does not yield a valid v3 result, it falls back
to a root GET, except an explicit GetHeadersError is thrown. The root GET returns legacy anisette
JSON. [Remote header flow](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/RemoteAnisetteDataProvider.swift#L53-L106)

For fresh provisioning, AnisetteKit still contacts Apple directly for lookup, SPIM, PTM, and TK. The remote provider
receives the identifier and SPIM over WebSocket and returns CPIM; it later receives PTM/TK and returns the opaque blob.
This is remote ADI execution/transport; it does not make the remote service the Apple login endpoint. No provider
credential or server authentication token is added by this
client. [Provisioning orchestration](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L231-L290), [WebSocket provider protocol](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/RemoteAnisetteDataProvider.swift#L108-L201)

```mermaid
flowchart LR
    subgraph LocalPath[Local execution]
        App1[App]
        Side1[SideSign]
        Kit1[AnisetteKit]
        Loader[Unicorn or macOS ELF loader]
        Libs[Downloaded or caller-supplied ADI libraries]
        App1 --> Side1 --> Kit1 --> Loader --> Libs
    end
    subgraph RemotePath[Remote provider]
        App2[App]
        Side2[SideSign]
        Kit2[AnisetteKit]
        Service[Chosen provider operator]
        App2 --> Side2 --> Kit2
        Kit2 -->|identifier, blob, SPIM, PTM, TK| Service
        Service -->|headers, CPIM, new blob| Kit2
    end
    Apple[Apple lookup and provisioning]
    Kit1 -->|lookup, SPIM request, CPIM finish request| Apple
    Kit2 -->|lookup, SPIM request, CPIM finish request| Apple
```

A provider operator’s retention, internal implementation, and security controls are **Unresolved**. The source
demonstrates transmitted fields, not operator behavior.

## 19. SideSign Authentication Integration

The app obtains anisette data before it calls AuthManager.signIn. SideSign authentication receives Apple ID/password and
an AnisetteData value; it puts anisette fields into GrandSlam client parameters and headers, then performs SRP and
response processing. GSACryptoKit supplies SRP primitives; it does not implement ADI
provisioning. [App call path](../../ref/SideStore/SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift#L65-L67), [auth call](../../ref/SideStore/SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift#L145-L164), [auth initialization](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L18-L68)

The 2FA context holds the same AnisetteData; after verification, authentication recursively calls authenticate with the
same value. A fresh anisette fetch is not visible in this 2FA continuation path. Anisette data is therefore an input to
authentication, not proof of successful login or signing
authorization. [2FA context and recursive call](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L193-L232), [2FA request headers](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L896-L925)

## 20. Official SideStore Integration

SideStore selects on-device or remote behavior from its useOnDeviceAnisette setting. Remote mode fetches active server
URLs, reads the shared Keychain blob, resolves the stable UUID and request headers, uses SideSign failover, and saves a
newly returned blob. On-device mode uses a shared App Group .anisette directory when available or Application Support
otherwise, reads a nonempty Keychain blob, and asks SideSign for remoteODA local
execution. [Provider selection and remote flow](../../ref/SideStore/SideStore/Core/Anisette/AnisetteProvider.swift#L12-L70), [on-device path](../../ref/SideStore/SideStore/Core/Anisette/OnDeviceAnisetteManager.swift#L13-L83), [App Group/default paths](../../ref/SideStore/SideStore/AppConstants.swift#L64-L70)

The app’s metadata source defaults to SideStore’s server list; its fallback ODA metadata URL is zzz.haus/oda.json. Local
native libraries are therefore obtained through runtime metadata and archive handling, rather than bundled in the
SideStore source tree. The app persists the returned blob to
Keychain. [Defaults](../../ref/SideStore/SideStore/AppConstants.swift#L64-L105), [blob persistence](../../ref/SideStore/SideStore/Core/Anisette/OnDeviceAnisetteManager.swift#L69-L83)

## 21. AltSideStore Comparison

| Behavior             | SideStore                                          | AltSideStore                                                                             |
|----------------------|----------------------------------------------------|------------------------------------------------------------------------------------------|
| Provider policy      | User setting selects on-device or remote           | Fetch forces on-device off                                                               |
| Remote server choice | Active configured server list and rotation setting | Auto defaults on; ordered candidates include multiple configured and hardcoded operators |
| Initial ADI state    | Reuses shared Keychain blob if decodable           | One-time migration purges the blob; subsequent calls reuse the shared Keychain value     |
| Failover             | SideSign’s server list failover                    | Auto mode can move across Mac/Windows candidates; candidate order may cross operators    |
| New blob persistence | Keychain                                           | Keychain and UserDefaults key SideSign.anisetteAdiBlob                                   |
| 2FA refresh claim    | No provider-level refresh requirement shown        | Comments say the UserDefaults copy and active mode support post-2FA OTP refresh          |

The pinned SideSign authentication continuation reuses its AnisetteData; a targeted search found no reader for
AltSideStore’s SideSign.anisetteAdiBlob UserDefaults value in the inspected AltSideStore tree. The comment’s intended
refresh behavior is therefore **Not found** in this source scope. AltSideStore’s error callback also records the
initially captured activeServer even when SideSign may be attempting a later failover candidate; failure attribution can
be
inaccurate. [Alt provider policy](../../ref/AltSideStore/SideStore/Core/Anisette/AnisetteProvider.swift#L13-L185), [candidate construction and callback](../../ref/AltSideStore/SideStore/Core/Anisette/AnisetteProvider.swift#L249-L367), [extra copy and mode](../../ref/AltSideStore/SideStore/Core/Anisette/AnisetteProvider.swift#L369-L379), [failover callback signature](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L508-L550)

Both app checkouts use the same SideSign commit and the same shared Keychain implementation. They differ in app policy,
not the SideSign authentication implementation. The automatic cross-operator selection is a privacy/trust change because
different operators can receive the identifier and ADI/provisioning data.

## 22. Security Findings

Severity indicates source-level priority, not exploitability. **Demonstrated: No** for every item; this investigation
did not execute code or construct malicious fixtures.

The P2 shared account/provider finding below is limited to possible Anisette identifier/blob crossover. It does not rate
the broader application credential and active-account/team separation design gate described in
[ALTSTORE.md §19.1](ALTSTORE.md#191-findings). Neither audit demonstrates successful cross-account misuse.

### P1 — ODA archive trust, path handling, and code loading

- **Confirmed source:** Metadata can provide an archive URL or inline payload and optional checksum. Checksum mismatch
  logs and continues. ZIP entry names are appended to the extraction root without a visible canonical containment check.
  After extraction, presence of two filenames is the acceptance check, then the local loader reads and executes those
  ELF libraries (Unicorn on iOS or the custom ELF loader on
  macOS). [Metadata](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L19-L74), [hash/extract/load setup](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L612-L656), [path handling](../../ref/SideStore/Dependencies/SideSign/Sources/Archiver/FileManagerZip.swift#L26-L60), [Unicorn loading](../../ref/sources/AnisetteKit/Native/anisette_core_uc.cpp#L70-L80), [macOS loading](../../ref/sources/AnisetteKit/Native/anisette_core_mac.cpp#L39-L69)
- **Preconditions:** Malicious or compromised metadata/archive, or a redirect/download path controlled by an attacker
  able to supply the payload.
- **Potential impact:** Writes outside the intended library directory within the process’s filesystem permissions;
  attacker-controlled native code executes inside the app process. No exploit was built or run.
- **Proposed mitigation:** Authenticate metadata with a pinned signing key; require a digest from authenticated metadata
  and fail closed on mismatch; limit archive and expanded sizes; reject absolute, .., and noncanonical paths; verify
  file type, architecture, and expected library set; stage then atomically promote vetted files.
- **Required validation:** Traversal and symlink fixtures, malformed/oversized ZIPs, missing/invalid/mismatched digest
  cases, redirect behavior, and a source-to-binary provenance review.

### P2 — Unbounded archive expansion

- **Confirmed source:** Decompression allocates Data (count: Int (entry.uncompressedSize)) from archive metadata without
  a total-size or per-entry
  cap. [Archive decompression](../../ref/SideStore/Dependencies/SideSign/Sources/Archiver/Archive.swift#L173-L244)
- **Preconditions:** A provider archive with attacker-controlled large size fields is accepted for extraction.
- **Potential impact:** Excessive memory use or process termination; not reproduced.
- **Proposed mitigation:** Bound archive bytes, entry count, per-entry size, aggregate expanded size, and compression
  ratio before extraction.
- **Required validation:** Boundary and oversized-archive fixtures on supported devices/simulators.

### P2 — Remote provider disclosure and transport choice

- **Confirmed source:** Remote v3 header calls disclose identifier and blob; provisioning sends identifier/SPIM and
  PTM/TK. URL scheme is not required to be HTTPS; http becomes ws for WebSocket provisioning. No provider authentication
  header is
  added. [HTTP payload](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/RemoteAnisetteDataProvider.swift#L53-L106), [WebSocket payload](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/RemoteAnisetteDataProvider.swift#L108-L201)
- **Preconditions:** User/app config selects a remote provider; cleartext exposure additionally requires a nonsecure URL
  path or network conditions that defeat transport security.
- **Potential impact:** Provider operator can receive and correlate stable identifier, blob, and provisioning messages;
  actual retention or misuse is unknown.
- **Proposed mitigation:** Require HTTPS/WSS, authenticate/allowlist providers, explain transmitted data before
  selection, expose operator identity, and keep Apple credentials/tokens out of provider calls.
- **Required validation:** Verify secure-scheme enforcement, certificate failures, server identity and protocol behavior
  with test services.

### P2 — Shared account/provider state

- **Confirmed source:** Identifier and blob use fixed Keychain keys in a synchronizable service. Logout preserves
  anisette data by default and does not clear identifier. Account export/import carries both
  values. [Keychain](../../ref/SideStore/AltStore/Core/Components/Keychain.swift#L43-L83), [logout](../../ref/SideStore/AltStore/Core/Components/Keychain.swift#L151-L169), [export/import](../../ref/SideStore/SideStore/Utils/importexport/ImportExport.swift#L66-L88)
- **Preconditions:** Multiple Apple accounts or providers use the same app installation, or exported state is moved
  between contexts.
- **Potential impact:** Stale state or provider/account crossover and correlation; successful cross-account misuse was
  not demonstrated.
- **Proposed mitigation:** Key state by provider and account scope where appropriate; define migration and export
  semantics; use protected storage; make provider changes explicit. Preserve state on logout unless product policy or
  provider error justifies invalidation.
- **Required validation:** Account/provider switching, import/export, logout choices, and sync behavior.

### P2 — Native execution has no visible bound or cancellation bridge

- **Confirmed source:** The Unicorn wrapper calls with zero timeout and count, which Unicorn documents as unbounded. The
  guest heap is bump allocated, free is a no-op, and exhaustion calls abort. C cancellation exists but Swift does not
  expose or invoke
  it. [Call limits](../../ref/sources/AnisetteKit/Native/Loader/elf_loader_emulator.cpp#L1241-L1300), [Unicorn contract](../../ref/sources/unicorn/include/unicorn/unicorn.h#L1031-L1048), [allocator](../../ref/sources/AnisetteKit/Native/Loader/elf_loader_emulator.cpp#L143-L156), [cancellation boundary](../../ref/sources/AnisetteKit/Native/include/anisette_core.h#L83-L125)
- **Preconditions:** A native provider call fails to return or consumes the guest heap.
- **Potential impact:** Hung call, memory exhaustion, or app-process termination; not reproduced.
- **Proposed mitigation:** Enforce instruction/time budgets, propagate cancellation to a safe native stop mechanism,
  bound buffers, and define loader teardown.
- **Required validation:** Deliberately stalled provider fixture, memory-bound tests, cancellation during each stage,
  and repeated-call lifetime testing.

### P2 — Unsynchronized manager and host-loader state

- **Confirmed source:** SideSign marks AnisetteDataManager @unchecked Sendable while it has mutable mode/provider/cache
  fields. Its remote cache omits request headers and blob from the key. The macOS bridge has process-global loader
  pointers and no mutex visible in its entry
  points. [Manager state](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L235-L255), [cache key](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L425-L455), [macOS globals](../../ref/sources/AnisetteKit/Native/anisette_core_mac.cpp#L26-L44)
- **Preconditions:** Concurrent calls or configuration/header changes during cached use.
- **Potential impact:** Races or stale anisette output are plausible; no crash or stale response was demonstrated. The
  Unicorn C entrypoints are separately mutexed.
- **Proposed mitigation:** Actor-isolate or lock mutable manager/native state; include all response-affecting inputs in
  cache identity; serialize same-identifier provisioning.
- **Required validation:** Concurrent requests with varied headers, identifiers, providers, and cache state under race
  instrumentation.

### P2 — Persisted blob lacks validation and atomic replacement

- **Confirmed source:** Disk reuse checks file existence only and reads bytes without schema or emptiness validation;
  disk write does not request atomic replacement. A failed provisioning can bypass the memory cleanup
  defer. [Disk and memory paths](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L171-L215)
- **Preconditions:** Empty, truncated, stale, or interrupted stored state.
- **Potential impact:** Provider rejection, repeated failures, or leftover temporary files; Apple behavior is unknown.
- **Proposed mitigation:** Store versioned metadata around opaque bytes, validate minimum structural properties if
  known, write atomically, and retain last-known-good state until replacement succeeds.
- **Required validation:** Empty/corrupt blob, process interruption, permissions, migration, and cleanup tests.

### P3 — Low-level identifier length contract is not enforced

- **Confirmed source:** C helpers format 16 UUID bytes and derive an ID from the first eight, but the C ABI has no
  identifier-length parameter. The public low-level Swift provider API accepts [UInt8]; the high-level client supplies
  UUID
  bytes. [C helper](../../ref/sources/AnisetteKit/Native/anisette_base.cpp#L110-L130), [provider API](../../ref/sources/AnisetteKit/Sources/AnisetteDataProvider.swift#L13-L18)
- **Preconditions:** A direct low-level caller passes fewer than 16 bytes.
- **Potential impact:** Out-of-bounds native read; no exploit was demonstrated.
- **Proposed mitigation:** Enforce exactly 16 bytes at every Swift and C boundary.
- **Required validation:** Unit/fuzz boundary cases for lengths 0 through 17 before native calls.

## 23. Lifecycle and Concurrency

| Area                   | Confirmed behavior                                                                                                                              | Limit                                                                             |
|------------------------|-------------------------------------------------------------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------|
| App on-device entry    | OnDeviceAnisetteManager is an actor                                                                                                             | Does not serialize every other SideSign or direct AnisetteKit caller              |
| SideSign manager       | @unchecked Sendable; mutable activeMode, localProvider, isCaching, remoteCache have no actor/lock in the shown class                            | Runtime race outcome is unverified                                                |
| Remote cache           | 30 seconds, keyed by server URL and UUID; omits headers and blob                                                                                | Stale/mismatched data is plausible, not observed                                  |
| Unicorn                | Global VM and mutex around exported provider calls                                                                                              | Calls serialize; guest heap remains allocated; no VM teardown call found          |
| macOS native           | Global loaders without visible lock                                                                                                             | Concurrent use may race; no crash inferred                                        |
| Swift cancellation     | Native provider protocol has no cancellation requirement; C cancel API is not called                                                            | Native work may outlive a canceled Swift task                                     |
| Remote WebSocket       | Session manager locks its registry and has cancelAll, but a targeted search found no cancelAll() call site                                      | Individual WebSocket calls can still throw; server timeout is not configured here |
| Temporary files        | ZIP temp file uses defer cleanup; native provisioning uses a different cleanup path; memory cleanup is installed only after resolution succeeds | Failure cleanup is incomplete in some paths                                       |
| Background/termination | No lifecycle-specific provider recovery was established in this scope                                                                           | Requires runtime/device validation                                                |

Sources: [manager state](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L235-L255), [cache and fetch](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L414-L470), [remote session manager](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/RemoteAnisetteDataProvider.swift#L17-L47), [temporary ZIP cleanup](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L638-L656), [blob cleanup](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L140-L215)

## 24. Error Taxonomy

Existing error values describe wrapper/service outcomes; recovery guidance below is **Proposed**. Preserve existing
state unless the provider gives a clear invalid/not-provisioned result. Do not delete state merely because Apple
authentication or a network request failed.

| Category                         | Existing representation / source                                                                                           | Proposed retry, state, and user policy                                                                           |
|----------------------------------|----------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------|
| Provider unavailable             | providerNotReady, noServersConfigured, allServersFailed, raw URLSession errors                                             | Retry after connectivity/config change; preserve blob; show selected provider                                    |
| Metadata unavailable             | serverListFetchFailed, downloadFailed, URLSession error                                                                    | Retry with bounded backoff; preserve valid library cache and blob                                                |
| Invalid metadata                 | JSON DecodingError, missingODAEntry, invalidURL                                                                            | Do not retry identical bytes; preserve prior state; show source/config error                                     |
| Archive unavailable              | downloadFailed, non-success status, URLSession error                                                                       | Bounded retry; preserve prior validated libraries                                                                |
| Archive integrity failure        | sha256Mismatch exists, but current mismatch path logs and proceeds                                                         | Proposed implementation must fail closed; never load mismatched bytes                                            |
| Archive extraction failure       | Archive corrupt/read errors, file write errors, decompressionFailed                                                        | Preserve previous library directory; retry only after a changed archive                                          |
| Native library load failure      | librariesNotFound, missingRequiredLibs, loaderFailed, symbolMissing                                                        | Preserve blob; do not repeatedly reprovision; ask for provider update/support                                    |
| Emulator initialization failure  | abort() if uc_open fails; no typed Swift error for process abort                                                           | Requires process-level recovery; proposed adapter should return typed failure                                    |
| Native execution timeout         | No configured timeout in wrapper; Unicorn execution error can map to negative code                                         | Add timeout/cancel; preserve state unless provider identifies invalid state                                      |
| Native execution crash           | abort, process termination, or loader/native errors                                                                        | Recover only through controlled process restart; retain last-known-good state                                    |
| Invalid identifier               | invalidArgument for null arguments; no size check or dedicated invalid-identifier error                                    | Reject before native call; request regeneration only under explicit policy                                       |
| Provisioning lookup failure      | httpError, invalidResponse, URLSession error                                                                               | Bounded retry for transient errors; preserve old blob; expose Apple endpoint error                               |
| Provisioning start failure       | adiError, httpError, invalid/missing SPIM                                                                                  | Retry only if transient; retain old blob; do not assume reprovision fixes service rejection                      |
| Provisioning finish failure      | adiError, httpError, invalid/missing PTM/TK                                                                                | Preserve old blob; retry with a new provisioning session, not partial session reuse                              |
| Invalid persisted blob           | No blob parser; provider errors become adiError; empty memory value triggers fresh provisioning                            | Keep backup until replacement succeeds; reprovision only on explicit invalid/not-provisioned result              |
| OTP/MID generation failure       | adiError, loader error, or missing response values; SideSign validates complete anisette headers                           | Retry once if transient; preserve blob; report which required output is missing                                  |
| Remote provider unavailable      | badServerResponse, URLSession error, allServersFailed                                                                      | Retry selected provider with backoff; provider switching requires explicit policy                                |
| Remote protocol mismatch         | invalidAnisetteData, badServerResponse; legacy root GET fallback; outdatedV1Server is declared but no throw site was found | Do not silently change operator; explain legacy/protocol incompatibility                                         |
| Authentication rejection         | DeveloperPortalError / server errors in SideSign, downstream of anisette                                                   | Do not purge ADI state automatically; distinguish credentials, 2FA, rate limits, and anisette errors             |
| State persistence failure        | Data.write or Keychain operation errors; some rinfo writes are suppressed with try?                                        | Keep last-known-good copy; surface persistence error; do not claim provisioning completed                        |
| Cancellation                     | Native C cancel exists but no Swift call; remote socket errors propagate                                                   | Cancel provider work and preserve old state; never clear state on cancellation                                   |
| Concurrent provisioning conflict | No dedicated error; global native or manager state can be shared                                                           | Serialize by provider and identifier; preserve valid state; ask user only for unresolved account/provider choice |

Error
declarations: [AnisetteKit errors](../../ref/sources/AnisetteKit/Sources/AnisetteError.swift#L11-L41), [C error codes](../../ref/sources/AnisetteKit/Native/include/anisette_core.h#L18-L47), [SideSign errors](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L172-L233), [SideSign authentication](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L362-L378)

## 25. Licensing and Redistribution

| Material                           | Evidence in inspected checkout                                                                | What remains unresolved                                                                                         |
|------------------------------------|-----------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------|
| AnisetteKit                        | LICENSE contains GNU AGPL version 3                                                           | Application of license to a byStore integration requires legal review                                           |
| SideStore                          | Root LICENSE contains GNU AGPL version 3                                                      | Scope of nested SideSign code and separate package use requires review                                          |
| GSACryptoKit                       | LICENSE contains GNU AGPL version 3                                                           | Integration obligations require legal review                                                                    |
| Unicorn source                     | Root COPYING identifies GNU GPL version 2; nested Unicorn documentation has BSD 3-Clause text | Pinned source does not establish license/provenance of the referenced release XCFramework                       |
| swift-crypto                       | LICENSE.txt is Apache License 2.0                                                             | Preserve applicable notices and review included components                                                      |
| SideSign package                   | No standalone LICENSE, COPYING, or NOTICE file was found in the inspected submodule tree      | Exact license grant for separately consumed SideSign package is not established by a package-local license file |
| ADI .so libraries and ODA archives | Not present in inspected source tree; no accompanying license or provenance record found      | License and redistribution rights not established from inspected material                                       |

The wrapper’s license does not establish redistribution rights for the external ADI libraries. Runtime downloading,
bundling, caching, mirroring, or hosting those binaries each remains subject to provenance and license review. This
audit makes no legal
conclusion. [AnisetteKit license](../../ref/sources/AnisetteKit/LICENSE), [SideStore license](../../ref/SideStore/LICENSE), [GSACryptoKit license](../../ref/sources/GSACryptoKit/LICENSE), [Unicorn license](../../ref/sources/unicorn/COPYING), [swift-crypto license](../../ref/sources/swift-crypto/LICENSE.txt)

## 26. Platform and Distribution Constraints

| Claim                              | Evidence                                                                                         | Status                                                       |
|------------------------------------|--------------------------------------------------------------------------------------------------|--------------------------------------------------------------|
| AnisetteKit package platforms      | Manifest declares iOS 15 and macOS 12                                                            | Confirmed declaration                                        |
| iOS local default                  | Non-macOS branch selects Unicorn; ARM64 emulator is constructed                                  | Source path confirmed; device compatibility untested         |
| macOS local default                | Selects NativeAnisetteDataProvider, which invokes custom ELF loader                              | Source path confirmed; runtime compatibility untested        |
| macOS x86_64                       | README claims support; host ELF loader requires ARM64 machine type and is not an x86 emulator    | Unresolved documentation/source mismatch                     |
| tvOS / visionOS                    | README lists these platforms; manifest does not declare them                                     | Declared package support does not cover them                 |
| Simulator                          | README claims simulator support, but artifact slices and package build were not inspected        | Unresolved                                                   |
| Unicorn linkage                    | Darwin manifest references a remote XCFramework with checksum; non-Darwin links -lunicorn        | Declaration confirmed; artifact and build linkage unverified |
| App signing, entitlements, sandbox | No special entitlement is declared by AnisetteKit manifest; no distribution review was performed | App behavior and platform policy unresolved                  |

No claim is made that a particular distribution channel will accept or reject this design. The implementation choices,
dynamic ELF loading, custom memory protections, and missing artifact provenance require a platform-specific
review. [Package manifest](../../ref/sources/AnisetteKit/Package.swift#L12-L78), [README platforms](../../ref/sources/AnisetteKit/README.md#L26-L34), [loader protection and mapping](../../ref/sources/AnisetteKit/Native/Loader/elf_loader_host.cpp#L202-L210)

## 27. Candidate byStore Architectures

| Approach                     | Completeness and dependencies                                                                     | Trust, security, privacy                                                                                               | Licensing, platform, maintenance                                                                   | First-release fit                                          |
|------------------------------|---------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------------|----------------------------------------------------------------------------------------------------|------------------------------------------------------------|
| A. Remote provider only      | Can obtain headers and provision through a compatible v3 service; no local native binary required | Sends identifier/blob/provisioning messages to operator; provider must be explicit and authenticated                   | Lowest native burden; service uptime/protocol and operator maintenance remain                      | Viable if provider trust and interoperability are accepted |
| B. AnisetteKit local         | Uses pinned Swift/C++ wrappers plus Unicorn/macOS loader and both external .so files              | Avoids remote ADI operator for execution but expands in-process native attack surface and runtime archive supply chain | Source/artifact provenance, licenses, platform mismatch, no cancellation/limits need resolution    | Not ready until native gates close                         |
| C. Custom local adapter      | Small Swift interface around separately reviewed native provider                                  | Can narrow dependencies but still executes native code and needs trusted binaries                                      | Highest initial engineering and independent validation; can target required platforms deliberately | Not a first-release shortcut                               |
| D. Hybrid provider interface | Remote implementation first; local adapter optional later                                         | Makes provider choice explicit; can retain per-provider state and apply distinct trust rules                           | Moderate interface work; local platform/licensing burden deferred until justified                  | Recommended structure; ship remote-only capability first   |

Local is not automatically safer than remote; remote is not automatically trustworthy. A remote-only first release still
needs an explicit operator model, secure transport, data disclosure, tested provisioning protocol, and Apple
interoperability evidence.

```mermaid
flowchart TD
    Request[Anisette request]
    Policy[Explicit byStore provider policy]
    Local[Future reviewed local adapter]
    Remote[Configured remote adapter]
    Result[Anisette data plus optional new state]
    Apple[Apple provisioning endpoints]
    Request --> Policy
    Policy -->|Local enabled after gates| Local
    Policy -->|Remote chosen| Remote
    Local --> Result
    Remote --> Result
    Local --> Apple
    Remote --> Apple
```

## 28. Recommended Minimal byStore Integration

**Proposed:** Separate the authentication coordinator, provider configuration, anisette provider, ADI state store,
optional native adapter, remote client, Apple session store, and typed error mapping. Avoid importing SideStore’s
app-wide managers.

```swift
struct AnisetteRequestContext: Sendable {
    let accountScope: String?
    let providerID: String
    let identifier: UUID
}

struct AnisetteEnvelope: Sendable {
    let headers: [String: String]
    let replacementState: Data?
}

protocol AnisetteProviding: Sendable {
    var providerID: String { get }
    func makeAnisette(
        context: AnisetteRequestContext,
        existingState: Data?
    ) async throws -> AnisetteEnvelope
    func cancel(requestID: UUID) async
}

protocol ADIStateStoring: Sendable {
    func load(accountScope: String?, providerID: String) async throws -> Data?
    func replace(
        _ state: Data,
        accountScope: String?,
        providerID: String
    ) async throws
    func remove(accountScope: String?, providerID: String) async throws
}
```

These interfaces are design examples only. Keep OTP/MID headers in memory for the auth request; store only the stable
identifier and opaque ADI blob in protected storage. A future local adapter owns its vetted library directory and
provisioning workspace. The authentication coordinator obtains anisette data first, performs Apple authentication
separately, and returns a typed result that distinguishes anisette readiness, authenticated session, and signing
authorization. Provider switching should be explicit and should not transfer opaque blobs across providers unless
compatibility is established.

## 29. State Storage and Migration Policy

**Proposed minimal model:**

- Persist a random stable provider identifier and opaque adi.pb in Keychain using a namespace that includes provider ID
  and, where product semantics require it, an account scope.
- Do not store ADI blobs in UserDefaults or logs. Keep OTP/MID and request headers in memory only.
- Store local provider binaries in the app’s protected container only after integrity, architecture, provenance, and
  license gates pass. Store provisioning scratch data in a per-provider/per-identifier directory with restrictive file
  protection and cleanup.
- Do not silently reuse one provider’s blob for another provider. On provider switch, load that provider’s namespace or
  begin without a blob.
- On account switch, follow an explicit policy: reuse only if account independence is established; otherwise isolate by
  account or start fresh.
- Logout should clear Apple session credentials/tokens while preserving ADI state by default only if that is an explicit
  product policy. Offer a separate reset provider state action.
- Migrate legacy global keys transactionally: read old state, copy to the chosen namespace, verify the new record, then
  remove the old key only after user-visible successful migration.
- For corrupt state, retain a backup until replacement provisioning succeeds. Never destroy the last-known-good blob on
  an unrelated authentication or network error.
- Redact identifiers, blobs, OTP/MID, SPIM/CPIM/PTM/TK, credentials, and tokens from logs, crash reports, diagnostics,
  and analytics.

Trade-off: provider/account scoping reduces accidental crossover and correlation but may require additional provisioning
and storage. The correct account-binding rule is **Unresolved** until Apple/provider compatibility is demonstrated.
These are proposed defensive choices, not requirements proven by the reference implementation.

## 30. Security and Adoption Gates

### Remote-only gates

1. Require HTTPS/WSS and reject insecure schemes.
2. Identify the operator and get explicit provider selection; do not silently cross operators.
3. Document exact transmitted fields, data handling, retention policy, and service endpoints.
4. Authenticate the provider service and define certificate/error behavior.
5. Validate v3 header and WebSocket protocol behavior, including legacy response rejection.
6. Keep Apple credentials, 2FA codes, and Apple session tokens out of provider requests.
7. Scope identifier/blob state by provider and account policy; redact logs.
8. Prove fresh provisioning, existing-blob reuse, 2FA continuation, and authentication interoperability on a physical
   device.
9. Provide bounded retries, cancellation, and transparent provider errors.

### Additional local-native gates

1. Establish source-to-binary provenance for both ADI libraries and every Unicorn artifact.
2. Verify redistribution/runtime-download rights for each exact artifact.
3. Authenticate metadata and make digest verification fail closed.
4. Enforce safe archive paths, file types, architecture, sizes, and atomic installation.
5. Review ELF loader behavior, import hooks, memory ownership, and host filesystem access.
6. Add execution time/memory limits and cancellation propagation.
7. Serialize native calls and define deterministic loader/VM teardown.
8. Validate iOS device, simulator, supported macOS architectures, and OS versions using the exact distributable
   artifacts.
9. Exercise fresh provisioning, reuse, failure cleanup, update, and migration on physical hardware.

Passing documentation review does not close runtime, Apple service, provider-operator, or licensing gates.

## 31. Future Validation Matrix

All rows are **NOT EXECUTED**. Procedures are proposed and must use test accounts/services and synthetic state where
possible. Physical-device requirements identify evidence that a simulator cannot establish.

| Test                              | Preconditions / procedure                                                            | Expected result and evidence                                                       | Physical device?                                  | Status       |
|-----------------------------------|--------------------------------------------------------------------------------------|------------------------------------------------------------------------------------|---------------------------------------------------|--------------|
| Fresh provisioning                | Empty state; configured test provider; perform lookup/start/finish with test account | New opaque blob, valid headers; sanitized request/response trace                   | Yes for Apple interoperability                    | NOT EXECUTED |
| Existing blob reuse               | Valid test blob, stable identifier; request headers                                  | No reprovision start/finish; provider returns valid headers                        | Yes for Apple acceptance                          | NOT EXECUTED |
| Invalid blob                      | Corrupt synthetic blob; request headers                                              | Typed invalid-state failure; old state retained                                    | No for adapter logic; yes for Apple result        | NOT EXECUTED |
| Empty blob                        | Empty data in disk and memory modes                                                  | Disk and memory behavior handled explicitly; no silent corrupt persistence         | No                                                | NOT EXECUTED |
| Provider switch                   | Two isolated test providers with distinct state                                      | Provider B does not receive A’s blob without explicit compatibility policy         | No                                                | NOT EXECUTED |
| Account switch                    | Two test Apple accounts under one installation                                       | State follows documented account isolation policy                                  | Yes for account service behavior                  | NOT EXECUTED |
| Server outage                     | Stop or fault test provider                                                          | Bounded retry/cancel; no implicit operator switch; old state retained              | No                                                | NOT EXECUTED |
| Apple provisioning rejection      | Test environment/provider returns controlled rejection                               | Typed stage-specific failure; no destructive state reset                           | Yes for real Apple service acceptance             | NOT EXECUTED |
| Interrupted provisioning          | Cancel/network drop at lookup, start, and finish boundaries                          | Session cleanup; old blob retained; safe retry                                     | Yes for on-device cancellation                    | NOT EXECUTED |
| App termination                   | Terminate during download, extraction, provision, and persistence                    | No partial provider promoted; recoverable state on relaunch                        | Yes for iOS lifecycle                             | NOT EXECUTED |
| Concurrent requests               | Issue simultaneous calls for same/different identifiers                              | Serialized or isolated results; no cross-contamination                             | No for core logic; device for platform scheduling | NOT EXECUTED |
| 2FA continuation                  | Trigger 2FA after anisette fetch                                                     | Same/fresh-header policy is explicit; code does not expose credentials to provider | Yes                                               | NOT EXECUTED |
| Authentication retry              | Retry after credential or transient auth rejection                                   | ADI state preserved unless provider explicitly marks invalid                       | Yes                                               | NOT EXECUTED |
| Native library integrity mismatch | Supply missing, malformed, and mismatched digest archives                            | Installation fails closed before extraction/loading                                | No                                                | NOT EXECUTED |
| Native execution failure          | Fault loader, symbol resolution, guest memory, timeout                               | Typed error, bounded resource use, no process abort or stale cache                 | Physical device for final adapter                 | NOT EXECUTED |
| Storage migration                 | Seed legacy global keys; migrate to namespaced storage                               | New state verifies before old keys are removed                                     | No; device Keychain verification helpful          | NOT EXECUTED |
| Keychain after reboot             | Store state, reboot/lock/unlock, read according to protection class                  | Documented availability and sync behavior                                          | Yes                                               | NOT EXECUTED |
| Device identifier changes         | Change/reset provider identity using test state                                      | Explicit reset/reprovision policy; no accidental cross-binding                     | Yes for Apple acceptance                          | NOT EXECUTED |
| iOS version compatibility         | Test minimum and supported iOS versions with exact package artifacts                 | Build and runtime matrix passes on each target                                     | Yes                                               | NOT EXECUTED |
| Native provider compatibility     | Verify exact .so and Unicorn artifact architecture/ABI and behavior                  | Provenance, digest, architecture, symbol and runtime evidence recorded             | Yes for device variants                           | NOT EXECUTED |

## 32. Unresolved Questions

1. Who builds and publishes the exact libstoreservicescore.so and libCoreADI.so files, and from what source?
2. What versions and architectures are actually distributed by each ODA metadata source?
3. What are the actual ELF dependencies, symbol implementations, state format, and buffer ownership rules?
4. Does the current Unicorn XCFramework correspond to the pinned source and what platforms/slices does it contain?
5. Does macOS x86_64 support work despite the README/loader architecture discrepancy?
6. Which ODA endpoints are currently configured, how are redirects handled, and what operator controls metadata signing?
7. Do remote operators retain or log identifiers, blobs, SPIM, CPIM, PTM, or TK?
8. Which provider/authentication combinations pass current Apple service behavior, and what is the freshness/expiration
   policy for OTP/MID and adi.pb?
9. What standalone license applies to the pinned SideSign submodule and what redistribution rights apply to all
   downloaded native artifacts?
10. What are the exact Keychain synchronization, file-protection, and migration effects on supported iOS versions?
11. Are native calls actually cancellable safely, and can memory/VM resources be released without corrupting active
    sessions?
12. What app distribution and sandbox behavior applies to the custom ELF loader and downloaded executable libraries?

## 33. Source Reference Index

References are repository-relative from this documentation file. The ignored ref checkouts are local audit inputs and
are not included by the main repository.

| Area                                   | Source anchors                                                                                                                                                                                                                                                                                                                                                                                                                                                           | Use                                                              |
|----------------------------------------|--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------|
| Repository pins and ignored references | git rev-parse for each path in Section 3; .gitignore:2                                                                                                                                                                                                                                                                                                                                                                                                                   | Revision and cleanliness record                                  |
| AnisetteKit manifest                   | [Package.swift](../../ref/sources/AnisetteKit/Package.swift#L12-L78)                                                                                                                                                                                                                                                                                                                                                                                                     | Platform declarations, C++ target, Unicorn artifact URL/checksum |
| AnisetteKit client                     | [API/provider selection](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L15-L119), [reuse/headers](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L134-L229), [provisioning/HTTP](../../ref/sources/AnisetteKit/Sources/AnisetteClient.swift#L231-L390)                                                                                                                                                                                          | Provisioning and state lifecycle                                 |
| Provider API                           | [AnisetteDataProvider.swift](../../ref/sources/AnisetteKit/Sources/AnisetteDataProvider.swift#L13-L127), [constants](../../ref/sources/AnisetteKit/Sources/Constants.swift#L11-L54)                                                                                                                                                                                                                                                                                      | Provider contracts and required files                            |
| Native ABI and symbols                 | [C header](../../ref/sources/AnisetteKit/Native/include/anisette_core.h#L18-L130), [symbol table](../../ref/sources/AnisetteKit/Native/anisette_base.h#L175-L205), [UUID helper](../../ref/sources/AnisetteKit/Native/anisette_base.cpp#L110-L130)                                                                                                                                                                                                                       | Error values, ABI, names, identifier reads                       |
| Unicorn bridge and VM                  | [UC bridge](../../ref/sources/AnisetteKit/Native/anisette_core_uc.cpp#L41-L410), [emulator layout](../../ref/sources/AnisetteKit/Native/Loader/elf_loader_emulator.h#L33-L122), [allocator/hooks/calls](../../ref/sources/AnisetteKit/Native/Loader/elf_loader_emulator.cpp#L143-L203), [procedure execution](../../ref/sources/AnisetteKit/Native/Loader/elf_loader_emulator.cpp#L1241-L1300)                                                                           | Global VM, memory, bridge, execution limits                      |
| Unicorn API                            | [uc_emu_start](../../ref/sources/unicorn/include/unicorn/unicorn.h#L1031-L1048), nested docs submodule commit from Section 3                                                                                                                                                                                                                                                                                                                                             | Zero timeout/count meaning                                       |
| macOS loader                           | [macOS bridge](../../ref/sources/AnisetteKit/Native/anisette_core_mac.cpp#L26-L328), [ELF load/symbol resolution](../../ref/sources/AnisetteKit/Native/Loader/elf_loader_host.cpp#L423-L510), [relocations](../../ref/sources/AnisetteKit/Native/Loader/elf_loader_host.cpp#L628-L685)                                                                                                                                                                                   | In-process ELF loading and ABI assumptions                       |
| SideSign modes and errors              | [Modes/ODA schema](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L13-L107), [error enum](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L172-L233)                                                                                                                                                                                                                                          | Provider modes and typed errors                                  |
| SideSign manager/cache                 | [State and dirs](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L235-L312), [fetch/cache](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L414-L505), [failover](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L508-L550)                                                                                                                              | Cache, validation, modes, server failover                        |
| ODA metadata/archive path              | [Metadata resolution](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L552-L610), [hash/extract/load](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift#L612-L718), [ZIP extractor](../../ref/SideStore/Dependencies/SideSign/Sources/Archiver/FileManagerZip.swift#L21-L72), [archive parser/decompression](../../ref/SideStore/Dependencies/SideSign/Sources/Archiver/Archive.swift#L115-L121) | Acquisition, path handling, resource use                         |
| Remote provider                        | [Headers](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/RemoteAnisetteDataProvider.swift#L53-L106), [provisioning](../../ref/SideStore/Dependencies/SideSign/Sources/Anisette/RemoteAnisetteDataProvider.swift#L108-L228)                                                                                                                                                                                                                                   | HTTP/WebSocket trust and data                                    |
| SideStore app configuration/state      | [App endpoints](../../ref/SideStore/SideStore/AppConstants.swift#L64-L105), [remote provider](../../ref/SideStore/SideStore/Core/Anisette/AnisetteProvider.swift#L12-L70), [on-device manager](../../ref/SideStore/SideStore/Core/Anisette/OnDeviceAnisetteManager.swift#L13-L83), [Keychain](../../ref/SideStore/AltStore/Core/Components/Keychain.swift#L43-L83)                                                                                                       | App modes and persistence                                        |
| Sign-in and account export             | [SignInOperation.swift](../../ref/SideStore/SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift#L65-L67), [authentication input](../../ref/SideStore/SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift#L145-L164), [export/import](../../ref/SideStore/SideStore/Utils/importexport/ImportExport.swift#L66-L130)                                                                                                                     | App-to-auth boundary and state portability                       |
| AltSideStore policy                    | [Candidates/purge](../../ref/AltSideStore/SideStore/Core/Anisette/AnisetteProvider.swift#L13-L185), [failover/state](../../ref/AltSideStore/SideStore/Core/Anisette/AnisetteProvider.swift#L249-L385)                                                                                                                                                                                                                                                                    | Remote-only and duplicate blob behavior                          |
| SideSign authentication                | [GrandSlam input](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L18-L68), [2FA reuse](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L193-L232), [request](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L305-L378), [2FA headers](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L896-L925)           | ADI/authentication boundary                                      |
| Licenses                               | [AnisetteKit](../../ref/sources/AnisetteKit/LICENSE), [SideStore](../../ref/SideStore/LICENSE), [GSACryptoKit](../../ref/sources/GSACryptoKit/LICENSE), [Unicorn](../../ref/sources/unicorn/COPYING), [swift-crypto](../../ref/sources/swift-crypto/LICENSE.txt)                                                                                                                                                                                                         | Exact local license texts                                        |

## 34. Final Verdict

**Static audit status: Complete** for the exact source and configuration revisions in Section 3. The evidence
establishes SideStore/AltSideStore integration, AnisetteKit’s provider wrappers, the ODA acquisition path, Apple
provisioning exchanges, state reuse, and authentication boundaries.

**Native ADI internals: Not verified.** The actual .so implementations were unavailable and were not inferred from
wrapper names.

**Released binary provenance: Not established.** The ODA libraries and referenced Unicorn XCFramework were absent from
the local source trees; the manifest checksum is not provenance evidence.

**Redistribution rights: Not established** for the ADI libraries, ODA archives, or exact Unicorn XCFramework. Verified
source license texts are listed in Section 25; no definitive legal conclusion is made.

**Physical-device compatibility: Not verified.** No build, test, Apple request, authentication, or device operation
occurred.

**Recommended architecture:** The hybrid provider boundary is ready as a design direction. A remote-only first
implementation is ready to be specified, but it is **not production-ready** until provider trust, secure transport,
storage policy, cancellation, and physical-device Apple interoperability are validated. Local native execution is not
ready for adoption until the additional provenance, license, extraction, architecture, and resource-control gates pass.

