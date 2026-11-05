# Minimuxer source architecture and integration audit

## 1. Audit metadata and pinned revisions

- **Date:** 2026-11-05, Europe/Lisbon.
- **Scope:** complete static source audit of the pinned Minimuxer Swift packages,
  public/internal APIs, gateway implementations, test source and actual SideStore
  integration. Native sources were followed only far enough to establish the consumed
  protocol, completion, ownership and error boundaries.
- **Status:** source audit complete; no device/runtime acceptance is implied.
- **Product constraint:** byStore keeps **LocalDevVPN as a separate external application**.
  No embedded VPN provider is proposed or implemented.
- **Execution:** documentation only. No build, dependency resolution/update, credential
  or pairing-record access/generation, listener/VPN startup, authentication, device
  connection, installation, profile injection, commit or push was performed.

| Reference | Verified revision / artifact relationship |
|---|---|
| Minimuxer, `ref/SideStore/Dependencies/minimuxer` | `12be70dc2627307a16bfd2dc7a009080d5bec909` |
| Official SideStore, `ref/SideStore` | `cd260851ae99bf1fc946b123db24e89c8cd21dc6`, `develop` |
| IDevice, `ref/sources/idevice` | `3e55c8486b2057e40c1f74aaaa1155c82341cf76`, tag `v0.1.68-ss-3e55c84` |
| libimobiledevice wrapper/source | `0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a`, tag `1.4.0-ss-0f88f7b` |
| RemotePairingKit | `e3f70d16c0c551540a533a39d540e78e5b0a60a8` |
| ZIPFoundation | `22787ffb59de99e5dc1fbfe80b19c97a904ad48d`, `0.9.20` |
| EMProxy source | `6e117e140ca7cff4ff106bdefa18147552a0e592`, tag `v0.9.3` |
| OpenSSL wrapper repository | `fdc9231384f37f053dffe058fd6dfc6c5072dae5`, wrapper `3.6.2000` |
| External LocalDevVPN | `af3fd697803ada4ac2b8d518358f5ab0a534844c` |

All relevant HEADs were checked against [REF.md](../REF.md) before investigation and
again at completion. Related source roots follow REF's inventory; the libimobiledevice
source is `ref/sources/libimobiledevice-xcframework` and LocalDevVPN is
`ref/external-apps/LocalDevVPN`. Checkouts were not changed. The matching source/tag
does **not** prove that the released XCFramework was built from those bytes.

Root byStore remains `dev` at `2a0a5b7abd6be07e53ae70923a50a1b0ded2a264`.
Pre-existing modified REF/SIDESTORE files, untracked SIDESIGN/CODESIGNKIT documents and
`.idea/` were preserved. This task changes only this document, REF and targeted
SIDESTORE clarifications.

Evidence vocabulary is the existing convention: **Verified** = inspected implementation;
**Inferred** = reasoned consequence; **Unverified** = needs runtime/missing evidence;
**Not found** = scoped negative search. Issue classifications in §§16–19 are distinct
from evidence confidence. No exploit or runtime race was demonstrated.

`M` = Minimuxer implementation, `C` = its Common package, `G` = gateway,
`A` = official SideStore, `D` = delegated source boundary, `V` = external VPN,
`T` = tests. IDs resolve to pinned paths, symbols and lines in
[§28](#28-source-reference-index). Existing [SideStore](SIDESTORE.md),
[SideSign](SIDESIGN.md) and [CodeSignKit](CODESIGNKIT.md) audits supply application,
signing and cryptographic context; this report extends their device-service boundary.

## 2. Executive technical summary

**Verified:** Minimuxer is Swift orchestration over two concrete, synchronous native
gateway adapters. It composes a core façade, network observer/endpoint manager,
wireless-pairing façade, optional EMProxy, DDI mounter and an internal heartbeat helper.
The default singleton backend is IDevice. Both backends are linked by the main target;
selection changes the active object, not the package graph. [M00](#m00), [M01](#m01), [M02](#m02), [M03](#m03), [G01](#g01), [G02](#g02), [G03](#g03), [G04](#g04), [G05](#g05)

The reliable distinction is:

`record present → structurally parsed → backend initialized → endpoint resolved →`
`TCP reachable → paired service authenticated → requested operation completed`.

These are not equivalent. Core `start` loads state without proving live authentication;
`isReady` tests more conditions, but libimobiledevice can return a cached pairing-record
UDID after a live query fails. It also has Remote Pairing initialization blockers and
several optional operations whose implementation differs from their names. [M02](#m02), [G05](#g05)

Installation is AFC transfer **followed by** Installation Proxy, using either an IPA or
an expanded signed application directory. Normal refresh sequentially installs already
obtained provisioning profiles through misagent; it does not generate a CodeDirectory,
sign an IPA, transfer an application or invoke Installation Proxy. Profile acquisition
and authorization remain SideSign/Apple responsibilities. [A06](#a06), [A07](#a07), [A08](#a08), [A09](#a09), [A10](#a10), [G04](#g04), [G05](#g05)

The main adoption gates are explicit state/identity validation, deterministic endpoint
selection, backend capability policy, native-handle serialization, bounded deadlines,
accurate completion reports and secure pairing storage/proxy exposure. The observed
`Lockdown session failed: Socket(... BrokenPipe ...)` is traceable to the IDevice
Lockdown session boundary, but its root cause cannot be established from source or
the error string alone. Text matching currently translates it to `invalidVPN`; that
classification is not proof that the VPN caused it. [§19](#19-brokenpipe-diagnostic-investigation)

## 3. Repository and module architecture

| Package / target | Contents and actual role |
|---|---|
| Root `Minimuxer` | Public façade, composition root, core lifecycle/error wrappers, endpoint/network services, proxy, wireless pairing, DDI and EMProxy |
| Local `Common` → `MinimuxerCommon` | Pairing models/parser, protocol/defaults, FFI dispatcher, TCP probe/acceptor and logging |
| Local `DeviceGateway` → `DeviceGatewayAPI` | Public gateway protocol, base state/error types, RSP parsing/attach helper |
| `IdeviceGateway` | Rust IDevice C ABI client; direct TCP Lockdown and native RP tunnel/RSD |
| `LibimobiledeviceGateway` | C libimobiledevice clients; C++ RemotePairingKit/OpenSSL RP branch |
| `MinimuxerTests` | One EMProxy test source; two network/native integration tests, not a core install/refresh suite |
| Binary targets | IDevice, libimobiledevice, EMProxy; OpenSSL is a runtime transitive binary through RemotePairingKit |

Root/Common/DeviceGateway declare tools 5.9 and iOS 14/macOS 11/tvOS 14 floors. DeviceGateway
also publishes dynamic gateway products; the root target uses their ordinary library
products. Sources use newer Swift constructs (including typed throws, package access,
`nonisolated(unsafe)` and `@concurrent`); manifest tools/floors alone do not prove a
particular compiler/target build succeeds. Darwin route/socket APIs and Apple Network/
Combine/Foundation are implementation dependencies. No Linux compatibility was
established. [M00](#m00), [C00](#c00), [G00](#g00)

`Sources/Types/RawPacket.swift` implements the small usbmux plist frame.
`NetworkIfaceScanner.swift` contains private Darwin route structures, immutable-ish
interface/route models and the scanner, not a separate package. Logging exists in all
three modules; `debugLog` prints irrespective of the verbose flag. The README's
“serial GCD FFI utility” description is broader than code: the default queue is
`DispatchQueue.global()`, which does not serialize native calls. [M07](#m07), [M09](#m09), [M16](#m16), [C04](#c04)

## 4. Public API inventory

Grouped members below preserve the real contracts. A public API being unused by the app
does not establish that its internal helpers can be removed.

| Surface | Members / input → output | Important contract |
|---|---|---|
| `MinimuxerFacade` / `Minimuxer` | `shared`, `core`, `network`, `wirelessPair`, `emproxy`, `gateway`, `set(MinimuxerParams)` | Singleton object graph; set can replace gateway without stopping/loading it |
| `GatewayBackend` / `MinimuxerParams` | idevice/libimobiledevice; optional backend, RP port, probe timeout | Configures active object; no capability negotiation or complete range policy |
| `MinimuxerAPI` state | pairingFileType, isLoggingEnabled, isPairingFileLoaded, deviceProbeTimeout, statusPublisher | Loaded means protocol != unknown; subject is event based, not durable complete state |
| Lifecycle/configuration | getConnectionMode, bindConnectionConfig, start, stop, restart, reinitializePairingData | start requires connection binding; restart requires saved mount path/pairing bytes |
| Readiness/identity | isReady(network check default true, DDI default false), fetchUDID, testDeviceConnection, describeError | Result<Bool,error>; TCP test is not authentication; UDID semantics backend dependent |
| Transfer/install/remove | sendIpaAfc(Data), sendAppBundleAfc(URL), installIpa(bundleId), installAppBundle(bundleId,appName), removeApp, wipeContainer | Transfer and installation distinct; no progress callback or transactional receipt |
| Profile management | installProvisioningProfile(Data), removeProvisioningProfile(id), dumpProfiles(path,zip/raw) | Raw dump return contract differs by backend; see §15 |
| Debug/DDI | mountDDI(path), isDDIMounted, debugApp(appId), attachDebugger(pid) | Core debug attempts DDI first; neither required for ordinary install/refresh |
| AFC data access | afcListDirectory, afcReadFile, afcGetFileInfo, each with bundleId/path | IDevice uses House Arrest container; lib adapter ignores bundleId and uses device AFC |
| `NetworkObserverAPI` | start/stop, refreshEndpoint, pathPublisher, activeInterfaces; WiFi/wired/USB/bridge/utun/ipsec flags | Flags measure different observations; only WiFi is enabled in default core network gate |
| `DeviceConnectionMode` | localVPN, remoteServer, notConfigured | RemoteServer is direct device-service endpoint configuration, not a byServer API client |
| `ConnectionConfigBinding` / `ServicePort` | Sendable getter/setter closures and async port resolver; protocol+UInt16 port | Consumer owns persistent config/UI updates; callbacks need not complete synchronously |
| `LocalInterfaceInfo/Type` | Name, IP/IPv6/subnet, classification/priority/symbolName | Name heuristics; e.g. en0 → WiFi, utun → VPN; no authentication |
| `EMProxyAPI` / public `EMProxyImpl` | init, setHandshakeClient, start(host,port), stop | Native process-global WireGuard loopback helper; not a VPN provider |
| `WirelessPairAPI` | onPinReceived, onReadyToPair, onRequestPin; start/trigger/stop | Callback API; cancelling Swift task does not interrupt blocking native accept |
| `DeviceGatewayAPI` | start/stop, endpoint/logging/ports, identity, all device operations, heartbeat and wireless pair callbacks | Native adapter contract; public gateway allows bypassing core policy |
| `PairedDeviceRecord` | name/model/pairingFilePath/parsed PairingFile | Contains credentials through PairingFile; not just harmless display metadata |
| Pairing models/parser | PairingFile rawContent/rawData/mode/plist; LockdownPairingFile, RPPairingFile; parse/validatePairingFile | Presence checks, not cryptographic or expected-device validation |
| `PairingProtocol` / `PairingError` | lockdown/rppairing/unknown, defaultPort; unreadable/invalidPlist/incomplete/ambiguous | Unknown default uses RP on source iOS/tvOS17+ branch; explicit preferred unknown rejected |
| `BaseDeviceGateway` | init, pairing fields, endpoint/initialized flags, get/setPort, setters, cleanup/invalidate/stop | Open class with mutable unchecked-Sendable state, not actor isolation |
| RSP helpers | RSPStopReply, RSPProcessInfo, stringToHex/decodeHexASCII, findProcessPID | Name-substring/direct attach helper; not general trusted process identity |
| Common utilities | withFFIDispatch, matchingPriority, NetworkUtils.testTCP, TCPAcceptor init/accept, ConcurrencyUtils.toSendableDictionary | Global GCD/detached work, no cancellation bridge; converter omits arrays |
| Errors/logging/constants | MinimuxerError, MinimuxerServiceError, EMProxyError, DeviceGatewayError.Code, logging enums and constants | Many String reasons; native numeric/domain/phase information often lost |

`DeviceGatewayAPI.servicePort` derives getPort for the loaded pairing protocol.
Defaulted protocol extension methods delegate to required implementations; concrete
gateway extensions dispatch synchronous methods through `withFFIDispatch`. The concrete
gateway `shared` objects are additional singleton APIs, while the Minimuxer composition
root constructs its own gateway instances. Using both creates separate state owners.
`MinimuxerComponent` and `MinimuxerServiceError` exist, but do not themselves start or
supervise a background service. [M01](#m01), [M14](#m14), [G01](#g01), [G02](#g02), [G03](#g03), [G04](#g04), [G05](#g05), [C01](#c01), [C02](#c02), [C03](#c03), [C04](#c04), [C05](#c05), [C06](#c06), [C07](#c07)

## 5. Internal execution architecture

`Minimuxer.createInstance` builds one DeviceProvider containing the selected gateway.
Endpoint, connection manager, network observer, usbmux proxy, mounter, heartbeat,
wireless service and core all retain that provider. Its NSLock protects **replacement
of the object reference**, not fields/handles inside a returned gateway. Most helpers
retrieve `deviceProvider.gateway` dynamically. [M01](#m01), [M02](#m02), [M03](#m03)

`MinimuxerImpl.State` is an actor for status (stopped/inprogress/started), mount task,
last documents path and preferred protocol. DeviceEndpoint is an actor for selected IP.
DeviceConnectionManager is an actor for connection binding, route/reachability caches
and current mode. NetworkObserver has a small state actor for monitor bookkeeping.
Those actors do not serialize whole native operations or lifecycle transactions.
Gateway state and cached native connections are ordinary class fields. [M02](#m02), [M03](#m03), [M04](#m04), [M05](#m05), [M06](#m06), [M07](#m07), [G02](#g02)

`runWithChecks` is an error/priority wrapper despite its name. It creates a detached
medium-priority task via matchingPriority, runs the action and maps errors. It does
**not** call isReady, enforce expected device identity or create a job deadline.
Gateway methods dispatch synchronous C/Rust work to global GCD using a continuation.
Caller cancellation does not automatically cancel that detached task or queued native
work. [M02](#m02), [C04](#c04)

```mermaid
flowchart TD
    ST["SideStore boot and operation pipeline"] --> Wrapper["App Minimuxer wrappers"]
    Wrapper --> Facade["Minimuxer shared facade"]
    Facade --> Core["MinimuxerImpl"]
    Facade --> Wireless["WirelessPairService"]
    Facade --> EMP["EMProxyImpl"]
    Core --> Provider["DeviceProvider current gateway"]
    Core --> Net["NetworkObserverService"]
    Net --> Manager["DeviceConnectionManager actor"]
    Net --> Endpoint["DeviceEndpoint actor"]
    Net --> Proxy["UsbmuxdProxyServer"]
    Core --> Mount["Mounter"]
    Provider --> ID["IdeviceGateway"]
    Provider --> LIMD["LibimobiledeviceGateway"]
    ID --> Rust["IDevice C ABI / Rust runtime"]
    LIMD --> C["libimobiledevice C"]
    LIMD --> RP["RemotePairingKit C++ / OpenSSL"]
    Mount --> Zip["ZIPFoundation"]
    EMP --> NativeEMP["EMProxy Rust / boringtun"]
```

## 6. Initialization lifecycle

| Stage / exact entry | Inputs and state transition | Failure / cleanup / retry boundary |
|---|---|---|
| [A01](#a01) AppDelegate didFinishLaunching | Defaults/backend/probe/RP-port caches; optional logging; detached boot | Not one awaited device-ready transaction |
| [A02](#a02) performBootSequence | Fetch saved preferred/persisted pairing content; optional JIT check concurrently | No file → pairing prompt flag; startup errors logged |
| [A02](#a02) startMinimuxer | Optionally start EMProxy first, then minimuxerStart | EMProxy bind success is not device authentication |
| [A03](#a03) bindConnectionConfig | ConnectionConfig getters and async MainActor setters, RP Bonjour resolver | core binding immediately calls network.refreshEndpoint |
| M02 start | Requires mode != notConfigured; network.start; actor status=inprogress, save path/preference | No global start lock; failure does not restore previous complete state |
| G04/G05 syncStart | cleanup prior gateway, parse record, set pairing bytes/type, native parse/identity, initialized=true | Parsing/native conversion is not a live session |
| M02 optional proxy | lib gateway requiresUsbmuxd: overwrite USBMUXD_SOCKET_ADDRESS, require pairdict UDID, restart proxy | Failure can leave loaded state/monitor running; RP record issue in §9 |
| M02 start completion | actor status=started | No endpoint/auth/service proof, no automatic heartbeat start |
| M05/M06 route events | Scan interfaces/routes, TCP candidates, optional new port; update/clear endpoint and fake attach state | Stale/missing event or unsupported tunnel shape can leave no endpoint |
| [A02](#a02) post-start test | fetchUDID(forceLive:true), bypass app Keychain cache | Lib gateway may still return its record cache; not expected-device equality |
| M02 isReady | Loaded + started + configured mode + default WiFi + local VPN checks + endpoint TCP + gateway UDID + required proxy | Does not prove AFC/misagent/installation_proxy is usable |
| Operation call | Core → native service | Most calls have no automatic core readiness precondition |
| Stop/restart | Stop mount task, optional listener, gateway; restart from loaded bytes/saved path | Core stop leaves network observer/endpoint/EMProxy/wireless helpers outside its teardown |

Boot catches a post-start `MinimuxerError.invalidPairing` and sets/rethrows pairing
prompt state. Other live-test errors are logged with a “PAIRING FILE IS VALID” message
and swallowed. That log means the error was not classified invalidPairing, not that
authentication was proved. start itself can therefore return while device trust remains
unverified. Simulator wrappers start only network observation, skip most operations and
return a synthetic UDID; simulator success is not native acceptance. [A02](#a02), [A03](#a03)

```mermaid
sequenceDiagram
    participant App as SideStore AppDelegate
    participant Boot as AppBootManager
    participant PF as PairingFileManager
    participant MM as Minimuxer core
    participant Net as Network observer
    participant GW as Selected gateway
    participant Dev as Device endpoint
    App->>App: Select backend and defaults
    App->>Boot: Detached boot sequence
    Boot->>PF: Fetch preferred or persisted record
    PF-->>Boot: Record text or missing
    Boot->>MM: Bind config and start(record, path, preference)
    MM->>Net: Start monitor
    MM->>GW: Parse and load identity
    opt Gateway requires usbmuxd
        MM->>MM: Set process environment and start metadata listener
    end
    MM-->>Boot: started, or error
    Net->>Net: Resolve route and probe service port
    Net->>GW: Set endpoint IP
    Boot->>MM: fetchUDID(forceLive at app wrapper)
    MM->>GW: Fetch UDID
    GW->>Dev: Session and value request when implemented
    Dev-->>GW: Value or failure
    Note over GW,Boot: lib backend may return record cache after live failure
```

## 7. Connection state model

| Distinct fact | Actual source evidence | What it does not establish |
|---|---|---|
| Saved file | PairingFileManager filesystem/text read | Valid schema, device match or private-key usability |
| Recognized record | Required keys and selected PairingProtocol | Correct types, key lengths/correspondence, trust |
| Backend initialized | Gateway initialized flag/native parse | Live device authentication |
| Core started | M02 status actor reached started | Selected endpoint, VPN or service ready |
| Network satisfied | NWPathMonitor satisfied + uses WiFi (default) | Specific device route |
| VPN observed | Up interface named utun; optional ipsec check | LocalDevVPN identity, correct route or accepted record |
| Endpoint selected | Candidate/override/remote IP passes TCP probe | Expected target or protocol authentication |
| UDID obtained | IDevice live value; lib live value **or cached record fallback** | Uniform authenticated-device guarantee |
| Service opened | Native AFC/misagent/Installation Proxy connection/checkin | Requested mutation succeeded |
| Operation completed | Relevant response/native return checked | Whole batch atomicity, persistence consistency or future app launch |

This is a **descriptive model**, not an implemented unified state machine. Current core
status has only stopped/inprogress/started; its error results, published network changes
and mutable gateway fields can disagree during start/stop/replacement. Recommended
byStore states in §23 must explicitly represent evidence and the expected identity.

isReady(withNetworkCheck:false) skips only the WiFi gate, not pairing/status/route/
authentication/proxy checks. withDDIMountCheck:true returns `success(false)` if DDI is
not mounted; that is not a failure enum. Some consumers inspect only whether Result is
success. Network statusPublisher is PassthroughSubject: no replay/current-state contract.
[M01](#m01), [M02](#m02), [A03](#a03), [A15](#a15)

## 8. Pairing protocols and trust

### Lockdown

C01 requires WiFiMACAddress, SystemBUID, RootPrivateKey, HostPrivateKey, HostID,
RootCertificate, UDID, EscrowBag, HostCertificate and DeviceCertificate keys. The typed
model exposes some certificate/identity fields, retaining all raw bytes/dictionary.
Values are cast optionally; UDID/SystemBUID can default empty. Type/key/certificate
correspondence and expected target are not established by key presence.

IDevice stores a native IdevicePairingFile. For a service call it creates a direct TCP
provider using a temporary parsed record; Lockdown connects to device port 62078.
Native Lockdown start_session first tries ProductVersion (failure can be discarded),
sends StartSession with HostID/SystemBUID, checks EnableSessionSSL/SessionID and upgrades
the transport using pairing credentials. Service helpers then start named services and
their optional TLS session. Swift identity fetch explicitly starts that session before
UniqueDeviceID. [G04](#g04), [D01](#d01), [D02](#d02), [D03](#d03), [D04](#d04), [D05](#d05)

libimobiledevice starts from record UDID, discovers a Network device through the fake
usbmux metadata and its C lookup, then `lockdownd_client_new_with_handshake` performs
session establishment. The proxy supplies raw pairing record/SystemBUID to libusbmuxd
clients; Minimuxer does not register a real device with system usbmuxd. [G05](#g05), [M08](#m08), [D13](#d13)

### Remote Pairing and RSD

C01 recognizes private_key/public_key/identifier. It is a different key-based record,
not interchangeable with a Lockdown certificate record. Both key sets without preference
are ambiguous; preferred protocol validates only that set; preferred unknown is rejected.
The parser's Sendable conversion drops arrays/unsupported object types. [C01](#c01), [C02](#c02), [C05](#c05)

IDevice uses native RP parsing and `tunnel_create_rppairing_with_options` to obtain an
adapter and RSD handshake, caches them, then service-specific `*_connect_rsd` functions
connect advertised remote services and perform the native checkin. Its native dependency
owns pairing cryptography, tunnel/transport and RSD implementation; Swift does not
reimplement those. RP port 49152 is a fallback; SideStore discovers/overrides the outer
pairing daemon port, while inner RSD service ports come from the handshake. [G04](#g04), [D12](#d12)

The lib adapter has an alternate RemotePairingKit path: identity_from_plist →
client_new → pair_verify → create_tunnel_listener/get_encryption_key → TLS tunnel →
RSD connect/service lookup → stream/checkin. It sends RSDCheckin then reads two replies
without validating their semantic success. Presence of that code is not a working
backend contract: initialization/cached-UDID/proxy blockers are documented in §9. [G05](#g05), [D12](#d12)

### Storage, invalidation and wireless setup

Minimuxer normally receives record text; SideStore owns saved files and protocol
selection. Import uses security-scoped reads, UTF8/Latin1 text conversion, parse/save
and persisted active protocol. save removes the previous same-protocol file before its
atomic write, so a failing replacement can lose it. No runtime record was read here.
Minimuxer does not automatically reset/re-pair after an auth error; protocol switching,
file deletion and user prompts belong to the application. [A05](#a05)

Wireless pairing is **additional setup**, implemented only by IDevice. Passive mode
prepares a native pairable host, advertises Bonjour, accepts an incoming TCP connection,
handles PIN callbacks and writes a returned RP record. Active mode generates identity,
connects to supplied target IP/port, waits up to 60 seconds for UI PIN and writes output.
The native accept and pairing call remain blocking despite task cancellation. Default
filename sanitization exists; a caller-provided filename resolver is not confined by
the gateway. No wireless path was executed. [M11](#m11), [G04](#g04), [C07](#c07)

WirelessPairService uses callbacks on MainActor for UI/completion, maintains task handles
under locks, and submits a default PIN if no onRequestPin callback is installed. PIN
text is interpolated into always-on debugLog in both service/gateway paths. Parsed
output/saved record is not proof every later device service will authenticate. [M11](#m11), [G04](#g04), [M16](#m16)

## 9. Gateway implementations and compatibility matrix

| Backend/protocol | Transport and startup | Install / refresh | Important limit |
|---|---|---|---|
| IDevice + Lockdown | Direct TCP to endpoint; pairing-file provider; no core fake usbmux requirement | AFC + Installation Proxy; misagent | Live session/route/device eligibility still required |
| IDevice + RP | Native paired tunnel, adapter + RSD handshake/cache | RSD service wrappers for AFC/install/misagent | Native service-connect retry once; unsafe shared-handle concurrency requires validation |
| libimobiledevice + Lockdown | Fake usbmux Network metadata plus C lookup/handshake | C AFC/instproxy/misagent | UDID cache fallback; profile service-name mismatch; different file-scope semantics |
| libimobiledevice + RP | Alternate C++ RP/tunnel/RSD implementation present | Raw RSD request implementations present | **Blocked by ordinary initialization path at this pin**, not equivalent support |
| Either + remoteServer | Configured reachable IP used as device-service endpoint | Same selected gateway/protocol | Not a REST/API signing server; service routing must work to all negotiated ports |
| Either + localVPN | External route supplies peer; core requires utun and source-specific additional ipsec guard | Same gateway/protocol | Requires observed supported route shape, not merely external app “connected” UI |
| lib + wireless pair | Public methods immediately throw unsupportedOperation | N/A | No native pairing-setup equivalence |
| IDevice + PID debug | RP only; Lockdown throws unsupportedOperation | Optional | Does not change install/refresh requirements |

**Verified source issue: lib RP bootstrap.** syncStart cleans cachedUDID, then for RP
sets only rpIdentity. verifyInitialized requires initialized **and cachedUDID != nil**,
and withRPClient/fetchUDID depend on it. Additionally core restartMuxerServer requires
a `UDID` field in pairingDataDict, absent from the ordinary three-key RP schema. No
public operation populates the private cachedUDID for that RP startup path before
these guards. Therefore the existing RP implementation cannot be treated as usable
through normal façade startup. This is a static control-flow finding, not a device
experiment. [G05](#g05), [M02](#m02), [C01](#c01)

**Verified limitation: cached identity fallback.** In lib Lockdown mode, failed live
UniqueDeviceID queries are caught and the stored record UDID is returned. The app
forceLive flag bypasses only its Keychain cache, not this fallback. IDevice instead
requires a nonempty live result. Neither core path compares the returned identity with
an independently selected expected device before mutation. [G04](#g04), [G05](#g05), [A03](#a03)

Further differences: lib's DeviceService.misagent is
`com.apple.mobile.MCInstall.shim.remote` even on Lockdown service startup; the consumed
native C and Rust sources name Lockdown `com.apple.misagent`, and Rust RP names
`com.apple.misagent.shim.remote`. lib's RSD lockdownd string also differs from Rust's
`com.apple.mobile.lockdown.remote.trusted`. These are verified literal differences;
actual advertised services/OS acceptance must be tested, not automatically assumed
interchangeable. [G05](#g05), [D09](#d09), [D13](#d13)

lib RP debug methods only open a service and log, without attach/detach. lib wipeContainer
vends the container without deleting files; its AFC file methods ignore bundleId.
IDevice wipe traverses/removes container contents but suppresses individual remove
errors. These contracts must be represented explicitly in capability policy. [G04](#g04), [G05](#g05)

## 10. Native FFI boundaries and ownership

| Boundary | Borrowed inputs / returned ownership | Cleanup and error contract |
|---|---|---|
| IDevice pairing parse | Data.withUnsafeBytes valid only for call; native creates opaque pairing object | matching idevice_pairing_file_free or rp_pairing_file_free |
| TCP provider | sockaddr/CString borrowed; temporary pairing file consumed on successful idevice_tcp_provider_new | provider owns record; idevice_provider_free for owned provider |
| Service connect | Provider borrowed on ordinary success; returned typed client owned by Swift scope | Each client's *_free in defer; **error ownership differs by native function** |
| IDevice RP tunnel | Native creates adapter and RSD handshake | Cached until invalidate/cleanup; adapter_free and rsd_handshake_free |
| IDevice errors | IdeviceFfiError with code/sub_code/allocated CString | Read before idevice_error_free; Swift usually keeps String reason only |
| plist inputs | withUnsafeBytes/CString borrowed; plist_new_* owns created nodes, dict_set_item transfers child | plist_free for root/returned owned nodes; borrowed dictionary children not freed separately |
| Native strings/data/lists | Copy C bytes into Swift String/Data before release | idevice_string_free/idevice_data_free/afc_file_read_data_free/misagent_free_profiles or documented free |
| C lib device/session | idevice_new_with_options → owned device, handshake client, service descriptor/client | idevice_free, lockdownd_client_free, descriptor_free and service free in nested defer |
| RemotePairingKit | Fixed-size identity struct copied into gateway; client/tunnel/RSD/stream handles | client_free, tunnel_close, rsd_free, service_stream_close; plist buffers free after copying |
| Wireless callbacks | Retained Unmanaged context for native synchronous call; PIN CString callback and returned peer | Context release and peer/record frees after call; cancellation does not revoke callbacks |
| EMProxy | Borrowed address CString, process-global callback and integer status | start/stop native global server; no instance-specific native handle |
| OS sockets/network | Probe socket scoped close; TCPAcceptor fd closed on deinit; NW objects reference owned | Blocking accept/FFI not interrupted by Swift task cancellation |

Native ownership was checked concretely, not inferred from names. For example,
`ffi/src/lockdown.rs::lockdownd_connect` frees provider on its error branch, explaining
the Swift providerToFree=nil convention there. `afc_client_connect` and
`misagent_connect` return an error without freeing provider; the shared Swift wrapper
still clears providerToFree for any connect failure. **Verified source ownership
mismatch:** those failure paths can leak the provider/record. No binary heap/leak test
was performed; artifact-to-source identity remains a separate assurance gate. [G04](#g04), [D01](#d01), [D02](#d02), [D08](#d08), [D10](#d10)

IDevice's `safeFreeError/safeFreePlist` only reject very small pointer addresses; that
does not validate provenance, allocator or lifetime. Parse-failure branches in syncStart
throw generic pairing errors without releasing the returned native error. getAppPaths
releases its outer result list but does not mirror all native per-item free conventions.
These paths need allocator-specific tests; do not replace frees based on C-like names
alone. [G04](#g04), [D05](#d05), [D06](#d06)

The active wireless PIN callback returns strdup(pinStr). Native get_pin copies the
borrowed C string into Rust String without freeing it, and Swift retains no pointer
for later release. This is another verified source allocation/release mismatch on
that optional path, with sensitive PIN bytes left in the allocation; no live PIN or
heap test was used. Retaining/releasing the callback context does not free this
separate C-string allocation. [G04](#g04), [D12](#d12)

withFFIDispatch uses a checked continuation on a global GCD queue, not a native serial
executor. Cached RP adapter/handshake are passed to Rust mutable references; a concurrent
invalidation can free those handles. Thread safety, callback lifetime, allocation
limits and cancellation require a dedicated native-boundary review. No native library
internals were certified by this audit. [C04](#c04), [G04](#g04), [G05](#g05), [D11](#d11)

## 11. VPN and transport architecture

### External LocalDevVPN contract

The pinned external app creates NEPacketTunnelNetworkSettings with configurable IPv4
interface/peer CIDRs, an included peer route and excluded default route. Its defaults
are interface `10.7.1.1/32` and peer `10.7.0.1/32`. Its packet loop swaps IPv4 source/
destination fields and writes packets back. It does not supply pairing identity,
provisioning, signatures or an installation service. IPv6 loopback behavior is not
implemented by that swap branch. [V01](#v01), [V02](#v02), [V03](#v03)

SideStore opens `localdevvpn://enable?scheme=sidestore` (or the external app/store URL).
Onboarding calls a connection check: an observed utun with `10.7.*` local IP is enough
for its UI, otherwise it probes peer/default IP with 200ms timeout. That is weaker than
core readiness and does not authenticate the device. byStore should adapt its own
external-app callback scheme and verify the route/session after returning; no external
VPN settings were changed here. [A13](#a13)

**Inferred required external contract:** LocalDevVPN must already be installed,
authorized and running with a route shape that the chosen Minimuxer mode can discover;
the peer must route the selected device-service port and negotiated service connections
back to the intended device. byStore owns pairing/backend/expected-device policy and
service checks. External app status, utun presence and a successful TCP connection are
separate signals. Keep that external boundary; do not embed its provider.

### Interface discovery and endpoint choice

NetworkIfaceScanner uses Darwin getifaddrs (up interfaces only) and sysctl route dump,
groups IPv4/IPv6/point-to-point destination addresses and attaches routes by interface
index. The raw route parser uses local Darwin structure definitions and pointer walks;
it does not comprehensively validate every message/cursor range. The input is a kernel
snapshot, but ABI/layout/race robustness still needs tests. [M07](#m07)

DeviceConnectionManager selects only **utun + at least one IPv4 + no IPv6 addresses**.
It ignores ipsec as the candidate tunnel class. Candidates derive from route gateways,
route destinations and point-to-point destination; self/unspecified/default/broadcast/
selected multicast/loopback addresses are filtered. Reachable candidate selection uses
task-group first completion; it is not proof of intended VPN/device and ordering is not
a stable route priority policy. TCP probes are synchronous on an actor, limiting the
claimed parallelism. [M05](#m05)

An override is probed, but NetworkObserver uses it only inside the branch where a
reachable auto-derived vpnIface exists. Thus an override does not independently rescue
an excluded IPv6-bearing tunnel or absent auto-candidate. RemoteServer uses a numeric
configured IP and the same port probe without utun/IPsec tests. [M05](#m05), [M06](#m06), [C06](#c06)

TCP probing opens a nonblocking IPv4/IPv6 socket, poll(POLLOUT), checks error flags and
SO_ERROR, then closes. It does not perform protocol/authentication. Default timeout is
250ms; public setters do not bound Int values before Int32 conversion/poll (negative
values and overflow need rejection). IPv6 scope handling is heuristic; no DNS resolution
is implemented by this numeric-IP probe. Native connections have separate timeouts;
the short probe is not a deadline for service calls. [C06](#c06), [M01](#m01), [M02](#m02)

### WiFi, cellular and protocol constraints

Default isReady requires NWPath satisfied **and WiFi**; wired/USB/bridge checks exist
but are commented out in that gate. LocalVPN additionally requires utun; source iOS 26.4+
Lockdown branch also requires an ipsec interface. This is a source policy guard, not
independent proof of a universal iOS limitation or that the pinned LocalDevVPN can
satisfy it. Its pinned provider is a packet tunnel, not an IKEv2 implementation. [M02](#m02), [V02](#v02)

SideStore's cellular mode bypasses the outer ensureReady check, rejects the WireGuard/
cellular combination and separately waits for refreshEndpoint + isReady(network:false)
after data toggles. The wait result and data restoration are application-level behavior;
Minimuxer does not manage cellular settings. No cellular/VPN/device tests ran. [A03](#a03), [A11](#a11)

### Optional WireGuard EMProxy

EMProxy is an app-side UDP WireGuard loopback server, not LocalDevVPN and not an embedded
NetworkExtension. Swift starts native Rust/boringtun through start_emotional_damage,
maps integer errors and optionally provokes TCP traffic for handshake. Native code
decapsulates, swaps IPv4 source/destination bytes and re-encapsulates; IPv6 packets are
ignored. Its native global handle makes repeated starts process-wide idempotent rather
than per-Swift-instance isolation. [M10](#m10), [D14](#d14)

Swift start requires handshake configuration, but returns even if the best-effort
10-second handshake-probe loop times out. Probe considers NWConnection ready or a
waiting NSError code 61 as success; that does not prove an authenticated device service.
One-second per-probe task and task-group cancellation are not a comprehensive deadline/
cancellation contract. Core start/stop does not start/stop EMProxy automatically; the
SideStore wrapper/boot controls it when enabled. [M10](#m10), [A02](#a02), [A14](#a14)

## 12. usbmuxd metadata proxy behavior

Only the lib backend requires this proxy for normal core startup. It sets the
process-wide `USBMUXD_SOCKET_ADDRESS=127.0.0.1:27015`, without restoring the previous
value on stop. The listener is implemented with `NWListener(using:params,on:port)` and
TCP parameters/local-endpoint reuse. **No explicit loopback host or required interface
is bound in this source**, despite its comment/log claiming 127.0.0.1. Actual reachability
on other interfaces is Unverified and must be tested securely, not assumed. [M02](#m02), [M08](#m08)

| Request | Implemented reply / limit |
|---|---|
| ListDevices | One fake Network device ID1, selected endpoint sockaddr bytes and record UDID; empty if detached |
| Listen | Result Number0 acknowledgment only; no ongoing attach/detach notifications implemented |
| ReadBUID | Loaded SystemBUID, or all-zero UUID fallback |
| ReadPairRecord | Full raw loaded pairing bytes; no authentication or requested record/device-ID validation |
| Connect / other | Unsupported; handler error swallowed, no structured failure reply |

This is **not** a complete usbmux stream forwarder. Network device discovery supplies
an IP to the native client, which then opens device/service sockets. currentEvent is
updated but not used to send a listener event stream. ReadPairRecord's raw bytes include
private pairing material; endpoint restriction/authentication is therefore a material
security boundary. A remote disclosure exploit was not demonstrated. [M08](#m08), [D13](#d13)

Incoming frames have 16-byte little-endian headers and a 16…4095-byte size guard. RawPacket
decodes plist and reply preserves tag; version/message aren't comprehensively enforced.
Aligned load operations on Data require validation. No client limit, request timeout,
connection authentication or accepted-connection registry is present. Stop cancels the
listener, not a tracked collection of active clients. Start can remain suspended if
listener is cancelled before ready because cancelled state does not resume its
continuation; stop skips work while started is false. Shared flags/current endpoint
also lack actor/queue confinement. These are source limitations and potential lifecycle/
exposure risks, not executed exploit/race results. [M08](#m08), [M09](#m09)

## 13. Complete installation execution trace

### SideStore caller and transfer contract

`PipelineRunner` performs group readiness and application identity preflight before
running per-app pipelines concurrently. Signing/provisioning and archive generation
are application/SideSign responsibilities, described in [SIDESTORE.md §18](SIDESTORE.md#18-complete-application-installation-flow)
and [SIDESIGN.md](SIDESIGN.md); Minimuxer accepts already prepared bytes/directories.
The core transfer/install methods do not repeat readiness checks automatically. [A03](#a03), [A06](#a06), [M02](#m02)

1. `SendAppOperation.execute` checks the context and resigned app, then invokes the
   cellular-data helper. When preferResignedIPA is true **and** ipaURL exists, it maps
   the IPA into Data and calls `sendIpaAfc`; otherwise it calls `sendAppBundleAfc`.
   Progress is app-assigned, not native bytes acknowledged. Its catch restores data;
   successful restoration is deferred to the install operation. [A07](#a07)
2. Wrappers call the matching core method; `runWithChecks` maps gateway errors but does
   not establish a session or deadline itself. Concrete async gateway methods bridge
   to synchronous FFI through global GCD. [A03](#a03), [M02](#m02), [C04](#c04), [G04](#g04), [G05](#g05)
3. The gateway opens AFC through Lockdown or RP/RSD, creates staging paths and writes
   bytes. Session/client/descriptor/file handles are scoped, subject to the ownership
   exceptions in §10. **Successful transfer is not successful installation.** [G04](#g04), [G05](#g05)
4. `InstallAppOperation.execute` requires the prepared signing certificate/bundle and
   profiles, stages application/self-update metadata, then chooses installIPA or
   installAppBundle according to preferResignedIPA. This selection does not repeat
   SendAppOperation's ipaURL fallback; normal pipeline preparation must make those
   assumptions agree. Minimuxer receives only bundle ID and optional app name, not
   a signed installation job or transfer receipt. [A08](#a08)
5. Installation Proxy receives the corresponding remote path. Its completion/error
   response is interpreted by the backend. The app adjusts progress, restores data
   and updates local metadata; self-update additionally has suspension/relaunch
   behavior outside Minimuxer. These are separate device and database outcomes. [A08](#a08), [G04](#g04), [G05](#g05)

| Backend / input | AFC staging and transfer | Installation Proxy request and completion |
|---|---|---|
| IDevice IPA | PublicStaging/<bundleId>/app.ipa; mkdir errors ignored; AFC mode4; whole Data passed to native write | installation_proxy_install with staged path and nil options; native watches responses until Complete |
| IDevice app directory | PublicStaging/<bundleId>/<appName>; recursive filesystem enumeration, mapped whole-file writes | Same native install with PackageType=Developer |
| lib Lockdown IPA | PublicStaging/<bundleId>.ipa; this path does not create PublicStaging first; one UInt32-sized AFC write, bytesWritten not checked | instproxy_install with nil callback; native synchronous status loop, **not** fire-and-forget |
| lib Lockdown directory | PublicStaging/<bundleId>/<appName>; mkdir results ignored; mapped whole-file UInt32 writes, short writes not checked | instproxy_install with PackageType=Developer and nil callback |
| lib RP IPA/directory | Same lib paths; raw AFC framing, up to 1MiB chunks, weak reply validation | Raw Install plist and response loop until Status=Complete or Error string; normal bootstrap is blocked as in §9 |

IDevice's native install calls watch_completion, not a detached unobserved install.
The consumed Rust implementation reads status plists until Complete and recognizes
ErrorDescription; its percent callback is a no-op at this FFI boundary. The C
libimobiledevice implementation chooses synchronous handling when callback is nil,
checks error/completion status, and can continue through repeated receive timeouts.
Neither gateway exposes native installation percentages to the Swift API. lib RP
uses a per-receive timeout (default 120000ms), without an overall job deadline; an
empty or malformed dictionary can continue the response loop. [D06](#d06), [D07](#d07), [D13](#d13), [G05](#g05)

### Partial effects, recovery and limits

- Directory enumeration derives relative paths by string replacement/trimming rather
  than a canonical containment proof. Symlink/metadata preservation is not an explicit
  archive fidelity contract. Bundle ID/app name are not comprehensively validated as
  device path components at this layer. [G04](#g04), [G05](#g05)
- lib RP raw AFC does not validate every header magic/sequence/length relationship;
  several mkdir/close replies are discarded. Write accepts non-Status or short Status
  replies in some paths. Directory writes additionally increment packetNum manually
  before a helper that increments it again. Compatibility impact is Unverified. [G05](#g05)
- No content hash/readback receipt, unique per-job staging namespace, complete remote
  staging deletion or transactional rollback was found. Repeated/concurrent writes
  for the same bundle can target the same paths. Client cleanup does not remove remote
  bytes or undo an iOS installation. [G04](#g04), [G05](#g05)
- A broken transfer can leave partial files; a lost install reply can leave completion
  uncertain even if the OS finished. Automatic replay of a mutation is not justified
  solely by a socket error. SideStore's RP port retry is conditional (§18); it provides
  no general transaction recovery. [A03](#a03), [A06](#a06), [G04](#g04), [G05](#g05)
- No authenticated installed-app inventory reconciliation or launch/entitlement test
  is part of these successful return contracts. Final usability requires independent
  device validation. [G04](#g04), [G05](#g05)

```mermaid
sequenceDiagram
    participant Run as SideStore pipeline
    participant MM as Minimuxer core
    participant GW as Selected gateway
    participant AFC as Device AFC
    participant IP as Installation Proxy
    Run ->> MM: isReady and identity preflight
    Note over Run: Prepare signed IPA or app directory
    Run ->> MM: sendIpaAfc or sendAppBundleAfc
    MM ->> GW: transfer prepared content
    GW ->> AFC: open, write staging, close
    AFC -->> GW: transfer replies
    GW -->> Run: transfer return or error
    Run ->> MM: installIpa or installAppBundle
    MM ->> GW: install staged path
    GW ->> IP: Install with options
    loop Until completion or error
        IP -->> GW: status response
    end
    GW -->> Run: completion or error
    Note over Run,IP: Device effects and local database commit are separate
```

## 14. Complete profile refresh execution trace

The ordinary `.refresh` step definition is updateAppCertificate → verifyCertificate →
fetchProvisioningProfiles → cacheResignedMetadata → refreshApp. It omits IPA download,
code re-sign, archive creation, AFC transfer and Installation Proxy. This is deliberate:
new provisioning profiles can renew authorization for already signed code when the
installed identity, App IDs, entitlements and OS policy remain compatible. It cannot
repair an expired/revoked/different signing certificate by merely replacing a profile.
Profile issuance and certificate policy belong to SideSign/application code. [A06](#a06), [A09](#a09)

`RefreshAppOperation.execute` obtains resigned context/profile data, toggles data if
needed, loops over the dictionary of main/extension profiles and calls the wrapper
`installProvisioningProfiles`. The wrapper invokes core installProvisioningProfile
for each Data; core delegates through runWithChecks to the selected gateway. Earlier
successful profiles remain if a later call fails. The app derives expiration from
profile dates, not a fixed seven-day extension, and updates its database separately.
The catch path restores data for ordinary refresh. [A03](#a03), [A09](#a09), [M02](#m02)

| Gateway branch | Actual request / response contract |
|---|---|
| IDevice Lockdown | Native misagent via com.apple.misagent; MessageType Install, ProfileType Provisioning, Profile bytes; status must be an unsigned zero |
| IDevice RP | RSD service com.apple.misagent.shim.remote; same native misagent request and mandatory typed status |
| lib Lockdown | Swift requests DeviceService.misagent=com.apple.mobile.MCInstall.shim.remote, creates C misagent client; misagent_install supplies ProfileType and parses native result |
| lib RP | Raw RSD Install/Profile dictionary omits ProfileType; only a present Int Status !=0 is rejected; missing/wrong-type Status can return success; ordinary bootstrap blocked |

The literal service-name discrepancy is not a proof the OS accepts or rejects every
version. It requires advertised-service and device tests before enabling the lib
backend for refresh. Native Rust/C result checking is stronger than the lib RP Swift
missing-status branch. Even a correctly parsed success is **service acknowledgment**,
not an independent readback that every app/extension uses the intended profile or
that launch/entitlements will pass. Minimuxer does not validate profile signature,
issuer, certificate, target UDID, App ID or entitlements against installed code before
injection. Native/iOS validation and application policy own those boundaries. [G04](#g04), [G05](#g05), [D08](#d08), [D09](#d09), [D13](#d13)

Cellular group mode with at least two apps can defer profiles into PendingProfileBatch
and run `InjectBatchProfilesOperation` later. That operation loops over prepared profile
sets; earlier effects are not rolled back. Its own body lacks a finally-style data
restoration on every error path, and its certificate-status/database behavior differs
from ordinary refresh. The cellular helper separately disables data and waits for an
endpoint/readiness check. These are app policies, not Minimuxer batch semantics. [A10](#a10), [A11](#a11)

Required preconditions: a live accepted pairing session; route to both initial and
negotiated service endpoints; supported backend/service spelling; correctly issued
unexpired profiles matching installed signatures and main/extension identities;
device eligibility and OS acceptance. Completion can fail at any of those distinct
boundaries. A local cached UDID or a TCP probe alone is insufficient. [A09](#a09), [G04](#g04), [G05](#g05)

```mermaid
sequenceDiagram
    participant Run as Refresh pipeline
    participant Portal as Profile provisioning outside Minimuxer
    participant MM as Minimuxer core
    participant GW as Selected gateway
    participant MA as Device profile service
    Run ->> MM: readiness and identity gate
    Run ->> Portal: verify certificate and obtain profiles
    Portal -->> Run: main and extension profile bytes
    loop Each profile
        Run ->> MM: installProvisioningProfile
        MM ->> GW: install profile bytes
        GW ->> MA: Install profile request
        MA -->> GW: status or error
        GW -->> Run: return or throw
    end
    Note over Run,MA: No multi-profile rollback or independent acceptance readback
    Run ->> Run: save profile-derived expiration metadata
```

## 15. Additional device operations

| Capability / exact entry point | Implementation and limit | byStore classification |
|---|---|---|
| fetchUDID / gateway getLockdownValue | Live IDevice session query; lib can return record cache; generic lockdown values exposed at gateway | Identity essential for install and refresh; generic values useful for diagnostics |
| removeApp | Installation Proxy uninstall; returns backend result, no cross-database transaction | Optional initial release app management |
| removeProvisioningProfile | misagent remove ID; no profile-selection/ownership policy | Optional; app Deactivate passes bundle identifiers, whose acceptance as native profile identifiers needs validation |
| dumpProfiles(raw/zip) | IDevice writes returned blobs under UUID-derived names; lib Lockdown returns XML String rather than directory; lib RP writes files with suppressed write errors | Diagnostics only; sensitive output requires controlled retention |
| afcListDirectory / ReadFile / GetFileInfo | IDevice House Arrest bundle container; lib uses general AFC and ignores bundleId | Outside minimal install/refresh; do not treat scopes as equivalent |
| wipeContainer | IDevice recursively removes with suppressed individual errors; lib vends container but does not erase it | Outside initial scope; destructive semantics need separate contract |
| mountDDI / isDDIMounted | Core Mounter, ZIPFoundation and image-mounter native service; automatic before debug, not normal install/refresh | Optional developer feature |
| debugApp / attachDebugger | RSP/debugserver process lookup and attach in IDevice; PID attach RP-only; lib RP stubs merely open/log | Optional JIT/debug, outside initial scope |
| Gateway performHeartbeat / HeartbeatService | Native heartbeat plus helper loop present; no core/public heartbeat.start or heartbeat.stop call found at this pin | Optional maintenance helper, not a promised active keepalive |
| WirelessPairAPI start/trigger/stop | IDevice PIN/native peer pairing; lib unsupported; returns persisted record metadata | Optional bootstrap/diagnostics; byServer/import bootstrap remains separate |
| Device inventory | getAppPaths is an internal IDevice debug helper; no public complete application-list API found | Add a narrow reconciliation contract only if needed later |
| Backup | Container file access exists; no public MobileBackup2/full-device backup engine found | Outside initial scope; app SideBackup orchestration is separate |

Core dumpProfiles zip mode creates a unique temporary directory, asks the gateway for
a raw directory path, ZIPs it and removes temporary data in defer. lib Lockdown's raw
XML return violates that shared path assumption. Native/profile-derived filenames and
try? writes need containment/error reporting review before exporting diagnostics. [M02](#m02), [G04](#g04), [G05](#g05)

Mounter synchronously downloads DDI archives/metadata using Data(contentsOf:) from
mutable upstream references, extracts ZIPs and uses fixed image/cache paths. No pinned
content hash was found in this acquisition path. Native image validation is not a
substitute for artifact provenance. lib Lockdown developer-image mounting ignores the
supplied image bytes and refers to a fixed /tmp/DeveloperDiskImage.dmg; personalized
mounting uses a placeholder helper/fixed path. Actual mounting equivalence is
Unverified. No downloads/mounts ran in this audit. [M12](#m12), [G04](#g04), [G05](#g05), [D15](#d15)

## 16. Concurrency and lifecycle safety

Classification distinguishes an inspectable source issue from an executed race or
runtime failure. No race detector, native heap test or suspension test was run.

| Classification | Evidence and consequence |
|---|---|
| Verified limitation | Small actor/lock scopes protect fields or references, not a start→authenticate→mutate transaction; global GCD permits overlapping FFI calls |
| Potential risk | Cached RP adapter/handshake/tunnel can be invalidated/freed while another operation uses it; mutable gateway fields are unchecked Sendable |
| Verified implementation issue | Provider ownership mismatch on AFC/misagent connect errors (§10); source error-path leak, binary manifestation untested |
| Verified limitation | Facade set replaces the gateway without stopping the old gateway, loading pairing into the new one or cancelling active operations |
| Potential risk | Start/stop/reinitialize can interleave around awaits; actor status writes do not serialize lifecycle; failure can leave status inprogress and partially started helpers |
| Verified limitation | Core stop cancels/awaits the mount task and stops required proxy/gateway, but does not stop network observation, EMProxy or wireless pair service, or clear all endpoint state |
| Potential risk | Mount-task read/cancel/store are separate actor operations; concurrent mounts may overlap. Cancellation does not interrupt synchronous download/FFI work |
| Verified limitation | Detached matchingPriority and continuation-based FFI have no cooperative native cancellation bridge; a cancelled caller can leave work/effects running |
| Potential risk | Proxy start cancellation can strand continuation; initializing listener may evade stop's started guard; accepted clients have no tracked stop/drain |
| Verified limitation | Network observer start check/set spans actor awaits; stop cancels its monitor/task, without creating a fresh monitor object for later use |
| Unverified behavior | Restart after cancelled NWPathMonitor, VPN transitions, background expiry, termination and reconnect require OS/runtime tests; source is not an acceptance result |
| Verified limitation | App per-app task groups can overlap gateway operations; progress objects do not serialize native sessions; same-bundle staging is shared |

Native Rust global and local Tokio runtimes are both built as multi_thread. Calling
LOCAL_RUNTIME.block_on does not establish a single serialized native queue. A native
timeout configuration exists, but it is not a proven overall deadline for all service
operations. Swift's TCP probe timeout is unrelated to that job lifetime. [C04](#c04), [C05](#c05), [D11](#d11)

If HeartbeatService were activated, its detached loop/stop flag and initial wait for
the proxy require explicit ownership; cancellation/stop is not uniformly checked in
that wait. A heartbeat reply is not a guarantee against iOS suspension. Current source
does not justify claiming this helper runs continuously at boot. [M13](#m13), [M01](#m01), [M02](#m02)

## 17. Security analysis

| Boundary | Verified property / limitation | Required assurance |
|---|---|---|
| Pairing credentials | Raw record includes private identity material retained in Swift and native memory; parser only checks required-key presence | Protect storage/access, prevent secret logging/export, define lifetime; do not treat parse as trust |
| Device identity | IDevice queries live identity; no core expected-UDID comparison; lib can silently fall back to record cache | Require authenticated identity and explicit target correspondence before any mutation |
| TLS peer trust | Native IDevice OpenSSL branch sets SslVerifyMode::empty(); Rustls custom verifier returns success for certificate and TLS12/TLS13 signature verification | Independently assess pairing/tunnel authentication and active binary features; generic CA/hostname/signature verification cannot be claimed from these branches |
| Proxy | No explicit loopback bind; unauthenticated ReadPairRecord returns full raw record | Verify/restrict binding, request identity and accepted clients before adopting lib backend |
| Endpoint policy | Numeric IP/TCP reachability and interface-name heuristics, not authenticated peer identity | Bind selected endpoint, record and observed device to a session generation; validate configuration range/scope |
| Untrusted framing | Raw AFC lengths may drive unbounded allocations/conversions; proxy packet parsing relies on Data loads and incomplete protocol validation | Bounded parser tests/fuzzing and exact framing validation |
| Native ownership | Mixed allocators, consumed/borrowed providers, cached mutable handles; concrete leak/cleanup discrepancies | Explicit ownership contracts, negative-path heap tests and concurrency review |
| Profile installation | Swift forwards bytes; iOS/native service decides acceptance; lib RP missing-status success | Strict status schema plus expected profile/identity checks and post-operation evidence |
| File/staging paths | String-derived staging paths and profile UUID filenames; no comprehensive canonical containment at this layer | Contained paths, unique jobs, controlled sensitive temporary output and failure cleanup |
| Native supply chain | Manifest URLs/checksums and source pins available; no released binary/source equivalence proven | Verify artifact hashes, feature/build metadata, full component licenses and reproducibility |
| Optional downloads | Mounter uses mutable remote references and synchronous extraction without content pin | Keep outside initial path; review acquisition, extraction and signature/provenance separately |

The Rustls verifier's name NoServerNameVerification understates its source behavior:
verify_server_cert **and both signature callbacks** return assertion success. It does
not merely omit hostname matching. The OpenSSL path also supplies host certificate/key;
that does not itself prove peer certificate verification. Which compiled backend/
features the released XCFramework uses remains Unverified. RP has additional pairing/
tunnel authentication, not certified by this limited boundary audit. [D04](#d04), [D17](#d17)

Logging toggles exist in three Swift modules and native adapters, but suppression is
not uniform: wireless PIN paths include direct printing and native logging has its
own callbacks. Logs can contain identity/endpoint/service details; profile dumps and
pairing records are sensitive. No real record, PIN, credential or private key was read
or copied during the audit. Future diagnostics should use synthetic fixtures and
redacted phase/error metadata, never raw pairing plists or profile/private-key blobs.
These are handling requirements, not evidence of an executed disclosure. [M11](#m11), [M16](#m16), [G04](#g04), [G05](#g05)

## 18. Error taxonomy and recovery boundaries

| Origin | Representation / conversion | Lost or ambiguous evidence |
|---|---|---|
| Swift parse/config/lifecycle | PairingError, MinimuxerInternalError and explicit MinimuxerError | Loaded/configured/connected are separate failures |
| Gateway | DeviceGatewayError.Code plus reason String | Backend-specific native domain, stage, service and numeric code not consistently structured |
| IDevice | Allocated IdeviceFfiError code/sub_code/message; ffi_err uses Rust Debug formatting | Swift often keeps only cleaned message; some codes printed rather than retained |
| libimobiledevice | C enum return values, often converted to raw integer text | Detailed status/error dictionaries frequently absent from app error |
| RPK/raw RSD | C++/C error codes and Swift status parsing | Invalid/missing plists may become empty dictionaries or success in specific lib RP paths |
| Core runWithChecks | Maps gateway errors; connectionFailed/serviceError containing selected network phrases become invalidVPN | Backend/protocol/remote mode not enough to distinguish actual VPN loss from trust/service/peer closure |
| App wrapper | asOperationError maps selected categories; other cases become invalidParameters with description | Additional category flattening; UI diagnosis weaker than original native stage |

`DeviceGatewayError.isVPNDrop` matches broken pipe/brokenpipe, reset, early/unexpected EOF,
no route and refused text only for connectionFailed/serviceError. It can label a
remoteServer or authentication/session socket error invalidVPN. `isRetryable` exists
in the error source but no consumer invocation was found in the pinned Minimuxer
Swift source; its existence is not an automatic retry engine. [M14](#m14), [M02](#m02), [G03](#g03), [D05](#d05), [A03](#a03)

Two distinct retry mechanisms exist:

1. IDevice RP performWithService retries **service connection** once after invalidating
   its tunnel/handshake; it does not retry every action failure or Lockdown session.
2. SideStore withRemotePairingRetry requires configured retry, loaded RP, eligible
   error and a **different** Bonjour-discovered port. Typed noDevice/notReachable/
   unknownUDID cases qualify; typed invalidVPN does not. Consequently the ordinary
   BrokenPipe→invalidVPN conversion is **excluded** from this retry, despite the
   helper's broad name. Untyped errors have a broader fallback. [G04](#g04), [A03](#a03)

Automatic recovery must preserve uncertainty: reconnecting transport does not undo
partial transfer/profile/install effects, and replacing pairing credentials is not a
generic repair for any socket error. Start/restart success alone is not a live trust
or service result. [M02](#m02), [G04](#g04), [G05](#g05)

## 19. BrokenPipe diagnostic investigation

Reported historical symptom (not reproduced in this task):

```
Lockdown session failed: Socket(Os { code: 32, kind: BrokenPipe, message: "Broken pipe" })
```

### Verified error construction

IdeviceGateway syncFetchUDID → syncGetLockdownValue("UniqueDeviceID") →
performWithEitherService → Lockdown TCP provider → lockdownd_connect →
lockdownd_start_session. On session error the Swift adapter reads the native message;
if broad pairing classification does not match, it throws connectionFailed with the
literal `Lockdown session failed:` prefix. Native ffi_err formats IdeviceError using
Rust Debug. This prefix identifies this IDevice wrapper boundary; lib's separate
withLockdown path emits its own C-code failure and does not construct this same
message. [G04](#g04), [D01](#d01), [D02](#d02), [D03](#d03), [D04](#d04), [D05](#d05), [G05](#g05)

Native LockdownClient::connect is plain TCP for this path, not an implicit duplicate
StartSession. start_session makes a best-effort ProductVersion query (failure swallowed
for that lookup), sends StartSession with HostID/SystemBUID/Label, reads the response,
requires EnableSessionSSL=true, then upgrades the Idevice stream to TLS. send_plist
writes a four-byte big-endian length, XML body and flushes; I/O errors propagate through
IdeviceError::Socket to FFI. Thus a write on an unusable connection in this exchange
can yield the supplied code 32 message. TLS-upgrade/library behavior is another native
boundary needing runtime phase evidence. The String alone does not locate the exact
write, prove the peer closed first or prove a bad pairing record. [D02](#d02), [D03](#d03), [D04](#d04), [D05](#d05)

The error's code/string is compatible with a local socket write after a connection
has become unusable; it does not identify who closed it, when the route changed or
which prior request failed. No packet capture, device log, native trace or current
runtime observation is available here. The original stage and native numeric codes
should be retained before core/app text classification obscures them. [D04](#d04), [D05](#d05), [M14](#m14)

### Hypotheses and discriminating evidence

| Hypothesis (Unverified) | What would distinguish it |
|---|---|
| Wrong IP/port/protocol, RP port sent to Lockdown or stale endpoint | Redacted selected mode/protocol, endpoint generation, actual service port, discovery and TCP/session phase trace |
| Stale HostID/SystemBUID/certificate or device trust state | Same route with explicit session rejection/native pairing code, expected identity comparison and user-approved non-destructive trust checks |
| VPN route loss/change, device unavailable or socket timeout | Timestamped path/interface/endpoint transitions and socket-close timing, tested separately from authentication |
| Native TLS/OS compatibility | Exact artifact/features, OS version, session response and TLS phase/error evidence; compare supported configuration with synthetic/controlled diagnostics |
| Concurrent invalidation, backend change or session lifetime race | Operation/session generation and handle ownership trace; controlled serialized versus overlapping operations |
| Device closes due to service/session policy | Native/device-side service logs and protocol trace; a generic BrokenPipe alone cannot establish policy |

```mermaid
flowchart TD
    E["Capture raw error domain, phase and operation ID"] --> B{"Which backend and protocol?"}
    B -->|IDevice Lockdown| C["Verify selected record type, numeric endpoint and port 62078"]
    B -->|RP| R["Verify discovered pairing port, tunnel and RSD service stage"]
    B -->|lib| L["Retain native C or RPK status; do not infer IDevice call path"]
    C --> N{"Path and TCP probe stable?"}
    N -->|No| V["Investigate external VPN route and endpoint changes"]
    N -->|Yes| S["Trace GetValue, StartSession response and TLS upgrade separately"]
    S --> I{"Explicit trust rejection or identity mismatch?"}
    I -->|Yes| P["Investigate selected trust identity without automatic reset"]
    I -->|No| T["Check native TLS version, socket-close timing and concurrency"]
    R --> T
    L --> T
    T --> Q["Repeat controlled serialized read-only probe with approved device access"]
    Q --> U["Preserve uncertain mutation outcome; avoid blind replay"]
```

This is a future diagnostic plan. No route, device, pairing or certificate was reset;
no new device connection was attempted. Definite root cause remains Unverified.

## 20. Dependency and licensing inventory

The root package builds **both** gateway adapters, not a dynamically fetched selected
backend. Common is shared by core/gateway. Deployment declarations are Swift tools 5.9,
iOS 14/macOS 11/tvOS 14; native binary slices and newer optional service availability are
separate compatibility gates. Foundation, Network, Darwin, Combine and OSLog are system
dependencies. Tests use XCTest and the same package/native graph. [M00](#m00), [C00](#c00), [G00](#g00)

| Dependency / exact pin | Runtime purpose / consumed boundary | License and unresolved distribution evidence |
|---|---|---|
| Minimuxer 12be70d… | Swift core, Common, DeviceGateway, all workflows | Root AGPL-3.0 text; retain notices and resolve only/or-later qualification |
| IDevice artifact v0.1.68-ss-3e55c84; source3e55c848… | C ABI to Rust pairing/TCP/tunnel, lockdown/AFC/installation/misagent/debug/mounter; runtime | Source MIT grant; full Cargo/native feature/component license inventory and artifact provenance still required |
| libimobiledevice artifact1.4.0-ss-0f88f7b; source0f88f7b… | C device/Lockdown/service APIs; runtime | LGPL-2.1 library text plus accompanying GPL/support files; bundled components/submodules and relinking/distribution requirements need separate review |
| RemotePairingKit e3f70d16… (main resolved commit) | C++ RP tunnel/RSD/service stream behind lib gateway; runtime | AGPL-3.0 text; C++17; separately carries OpenSSL binary |
| ZIPFoundation0.9.20 /22787ffb… | DDI extraction and profile dump ZIP in inspected runtime; README IPA-extraction claim not an actual core install path | MIT; platform Apple Compression or CZLib system fallback; preserve notices |
| EMProxy v0.9.3; source6e117e14… | start_emotional_damage / stop_emotional_damage / logging callback, optional WireGuard helper; runtime | AGPL-3.0 text; boringtun and full locked Rust transitive graph not audited here |
| OpenSSL3.6.2000 wrapper fdc92313… | RPK runtime C++ crypto/TLS; distinct from crypto-package test-only use elsewhere | Apache-2.0 text for OpenSSL3+; exact binary build/component notices/features need verification |
| LocalDevVPN af3fd697… | Separate external app route only; no code linked into Minimuxer | Custom StosVPN-derived license/attribution and redistribution restrictions; not a standard permissive license |

Declared binary URLs/checksums (manifest evidence only):

| Target | Release URL | Declared SHA-256 |
|---|---|---|
| EMProxy | https://github.com/SideStore/em_proxy/releases/download/v0.9.3/EMProxy.xcframework.zip#Minimuxer | `3998789c38d09b55e488d46e31897affc7bbcb9c244d7a9d5b2d5cf6afd916c3` |
| IDevice | https://github.com/SideStore/idevice/releases/download/v0.1.68-ss-3e55c84/idevice-xcframework-v0.1.68-ss-3e55c84.zip#DeviceGateway | `445702d53942597deb4cdec2c4122d16a3f4ac124ce26cd75b68dab3dad92416` |
| libimobiledevice | https://github.com/SideStore/libimobiledevice-xcframework/releases/download/1.4.0-ss-0f88f7b/libimobiledevice.xcframework.zip#DeviceGateway | `7ccbdd56b074807461fc43d2e32ba92f20df2501a6c14cf9f64a917e7f3fe6e7` |
| OpenSSL via RPK | https://github.com/krzyzanowskim/OpenSSL/releases/download/3.6.2000/OpenSSL.xcframework.zip#RemotePairingKit | `37846a8bd302cb2443eff47f1045ab844d0cd40bf82cc6159cfad9aa5c3eff9e` |

No archive was downloaded, inspected, hash-verified or built in this task. A declared
checksum identifies bytes SwiftPM expects; a tag or similar commit suffix does not
prove those bytes were built from the checkout. The OpenSSL wrapper's local binary
target is not proof of the separate RPK release artifact either. Missing evidence:
release attestations/build commands/compiler and feature flags, complete license
bundle, symbol/ABI correspondence, reproducible build and independent runtime tests.
Preserve existing lockfiles; no dependency resolution was performed. [M00](#m00), [G00](#g00), [D14](#d14), [D15](#d15), [D16](#d16), [D17](#d17), [D18](#d18)

The two XCTest test methods in EMProxyTests exercise native proxy/handshake behavior
with custom packet/crypto helpers. They do not provide general gateway, readiness,
ownership, install, refresh or cancellation coverage. They were read, **not run**, as
they would invoke runtime networking/native operations outside this task. [T01](#t01)

## 21. Exact SideStore integration matrix

Source IDs link to exact pinned files/functions in §28. “Native” names the eventual
dependency, not an assertion that every wrapper call reaches it (simulator/cache/error
guards can return first). These are the operational consumers; §28 also inventories
direct imports, UI/model consumers and lexical wrapper references with line anchors.

| SideStore source | Calling function / surface | Minimuxer API | Input → output | Required device state | Error handling | Native boundary | byStore relevance |
|---|---|---|---|---|---|---|---|
| [A01](#a01) AppDelegate | application(_:didFinishLaunchingWithOptions:) | wrapper minimuxerSetLogging → core.setLogging; sync backend defaults | defaults → configured singleton | None for configuration | launch/logging policy | Gateway log switches | Keep boot configuration explicit |
| [A02](#a02) AppBootManager | performBootSequence / startMinimuxer | minimuxerStart, fetchUDID(forceLive:true), optional startEMProxy | persisted record/path/protocol → loaded stack/query | Route/trust for real identity query | explicit invalid-pairing path versus other logged errors | Selected backend; optional EMProxy | Avoid “other error means valid trust” inference |
| [A03](#a03) MinimuxerWrapper | syncMinimuxerBackendFromUserDefaults | shared.set(MinimuxerParams) | backend/port/timeout defaults → gateway/config | No live device at set time | invalid override falls back | Both adapters compiled | Use capability policy; no live hot-swap |
| [A03](#a03) + A04 ConnectionConfig | bindConnectionConfig | core.bindConnectionConfig | getters/setters/resolver → mode/endpoints/service port | Configuration available | async UI setters are fire-and-forget tasks | None until probes/connect | External route contract |
| [A03](#a03) + A12 BonjourDiscoveryManager | resolveDiscoveredRemotePairingPort / resolveFirstService | shared.set remotePairingPort, network refresh through callers | _remotepairing._tcp. first service → UInt16 port | Bonjour visible; prefers loopback interface in wrapper | throttled/in-flight task, optional result | Network framework | Discovery is not paired identity proof |
| [A05](#a05) PairingFileManager | fetchPairingFile / parser helpers | MinimuxerCommon PairingFileParser; minimuxerPairingProtocol | persisted content/preference → selected record/type | Filesystem only | parse/ambiguity errors | No session merely to parse | Separate storage, selection, trust |
| [A18](#a18) PairingFileManagementViewModel | activate(proto:) | minimuxerSwitchPairingProtocol | selected protocol → stop/start using selected persisted file | Compatible record; live test later | async throws/UI handling | Selected gateway start | Preserve distinct record identities |
| [A13](#a13) OnboardingView | LocalDevVPNStep.checkStatus | core.testDeviceConnection; network flags | external URL scheme / peer → heuristic/probe | External app/route; TCP only | UI state; not authenticated success | OS network probe | Keep LocalDevVPN external |
| [A03](#a03) + A06 PipelineRunner | ensureMinimuxerReady / run group | core.isReady, network state | mode/cellular policy → success or OperationError | Loaded, started, route, identity, proxy as applicable | conditional RP retry; cellular branch skips outer check | Selected backend identity | Single explicit preflight per operation generation |
| [A07](#a07) SendAppOperation | execute | sendIpaAfc / sendAppBundleAfc wrappers | signed Data/directory → transfer result | AFC session/service | catches, data restoration, rethrow | AFC via IDevice/lib/RSD | Essential installation transfer |
| [A08](#a08) InstallAppOperation | execute / installApp | installIPA / installAppBundle | bundle ID/app name → install result | Matching completed staged upload; Installation Proxy | catches/data restoration; separate DB/self-update work | Installation Proxy | Essential installation completion/reconciliation |
| [A09](#a09) RefreshAppOperation | execute | installProvisioningProfiles → core.installProvisioningProfile | main/extension Data → individual result | Accepted pairing/profile service | sequential loop, earlier effects retained on failure | misagent/RSD shim | Essential profile-only refresh |
| [A10](#a10) InjectBatchProfilesOperation | execute | same profile wrapper | PendingProfileBatch → per-profile effects | Cellular route wait plus service | partial completion; restoration/date caveats §14 | Same misagent boundary | Optional batching; omit initially |
| [A11](#a11) CellularRefreshManager | waitForMinimuxerReady / turnOffDataIfNeeded | network.refreshEndpoint, isReady(network:false) | toggled data/path → Bool | Tunnel/service checks still apply | bounded app polling; callers may ignore Bool | OS route plus gateway identity | Optional mode, distinct from WiFi default |
| [A19](#a19) DeviceRegistrationFlow | registerCurrentDevice / fetchDeviceUDID | safeFetchUDID | cache policy → UDID | safe wrapper calls readiness | OperationError; can use Keychain cache afterward | Live query only if cache bypassed | Device/profile correspondence |
| [A20](#a20) EnableJITOperation | execute | safeFetchUDID, safeDebugApp | app identity → debug result | DDI/developer service plus readiness | throws | debugserver/RSP, native mount | Optional, outside initial scope |
| [A21](#a21) DeactivateAppOperation | execute | removeProvisioningProfile | bundle identifiers → removal attempts | misagent; native identifier compatibility unverified | per operation failure | misagent | Optional; distinguish profile UUID/App ID |
| [A22](#a22) UninstallAppOperation | execute | removeApp | bundle ID → uninstall result | Installation Proxy | throws; app DB effects separate | instproxy | Optional management |
| [A14](#a14) EMProxyWrapper | startEMProxy / stopEMProxy | emproxy.setHandshakeClient/start/stop, bindConnectionConfig | configured address/peer → native proxy status | Optional WireGuard setup; not necessarily live device | error mapping/wrapper policy | EMProxy Rust | Optional compatibility; not external VPN replacement |
| [A15](#a15) HealthCheckViewModel | fetchMetrics / observeMetrics | flags/pathPublisher, testDeviceConnection, isDDIMounted, fetchUDID, isReady(DDI:true) | config/observations → diagnostic UI metrics | Multiple independent probes | try? can flatten failures into false; lib identity caveat | Native identity/mounter + OS probes | Diagnostics must label stage, DDI optional |
| [A16](#a16) WirelessPairViewModel | startPairing / triggerPairing / stopPairing | wirelessPairing wrapper callbacks/start/trigger/stop, activeInterfaces | selected endpoint/PIN callbacks → saved record path | IDevice pairing/native accept; not ordinary ready stack | callback Result/UI/PIN prompt | IDevice wireless pairing | Optional setup, no auto-trust claim |
| [A17](#a17) ConnectionConfigView | commitChanges | bindConnectionConfig, RP-only fetchUDID(forceLive:true) | edited config → attempted query then binding | Route/trust for test; query precedes final bind/refresh | try? suppresses query failure | Selected identity query | Neither confirmation UI nor lib cache proves successful new configuration |
| [A23](#a23) DeveloperOptionsView | body action closures / dumpProvisioningProfiles / triggerStartEMProxy | safeDumpProfiles, logging/probe timeout, start/stopEMProxy | export/config actions → path/status | safe wrapper readiness for dump | UI handlers | Profiles/EMProxy | Sensitive diagnostics, not initial core |
| [A24](#a24) MyAppsViewController | viewDidLoad observation task | minimuxerStatusPublisher, isMinimuxerReady | events → UI state | Readiness varies | Result/UI error mapping | Gateway only on check | Subject is not full durable state |
| [A25](#a25) Legacy IntentHandler | confirm(intent:completion:) / handle(intent:completion:) | isMinimuxerReady | shortcut request → readiness outcome | Same core gate/cellular policy | intent handling | Selected backend | Optional shortcuts |

Additional active consumers inventoried in §28 include SettingsViewController logging,
BackgroundRefreshAppsOperation EMProxy startup, DevicesListView/AccountVerificationRow
identity queries and UserDefaults/AppConstants/Pairing UI model imports. Operation enum
cases named removeApp are **not** direct calls to the global device wrapper; they are
kept distinct in the lexical search inventory. No app call directly into gateway native
FFI was found outside the Minimuxer package. [A26](#a26)

Public core APIs with no direct SideStore caller found in the tracked Swift search:
wipeContainer, afcListDirectory/ReadFile/GetFileInfo, explicit mountDDI and restart.
safeAttachDebugger/attachDebugger wrappers exist without a separate app caller found;
debugApp can still mount DDI internally, and gateway helpers remain necessary for
other operations. Absence from app call sites is not proof a public/internal API is
safe to remove. The search is scoped to this pinned app source, not dynamic consumers
or future versions. [M01](#m01), [M02](#m02), [A03](#a03), [A26](#a26)

## 22. Minimal byStore requirements

These are recommendations (Inferred from the audited contracts), not implementation
or proof of compatibility. The smallest initial system needs:

| Priority | Required contract |
|---|---|
| Essential installation | Explicit selected device/record/protocol/backend; external route observation; authenticated expected identity; AFC upload and strict response checks; matching staged-path Installation Proxy request; completion and uncertain-result reconciliation |
| Essential profile refresh | Same device/session gate; independently issued profiles matching installed signer/App IDs; strict profile-service acknowledgment per profile; partial-result accounting; profile-derived expiration, with no unnecessary IPA signing/transfer |
| Required reliability | One owner for lifecycle and mutable native handles; serialize operations that share sessions/staging; operation/session generations; deadlines and cancellation policy; safe reconnect and bounded retries; no automatic identity reset |
| Recommended security | Secret storage/redaction; expected device binding; strict service/response/framing validation; explicit loopback-only proxy if used; contained files; ownership tests and binary/license assurance |
| Optional | Wireless record creation, EMProxy/WireGuard, cellular shortcuts, DDI/JIT/debug, profile export, container tools, batch refresh and backup integration |

Start with a single **qualified** backend/protocol combination. IDevice is the app's
default and has a more complete inspected install/refresh contract; this is a reason
to prioritize its validation, not certify it safe or functional on every OS. Keep
lib behind an explicit experimental capability gate until RP bootstrap, identity
fallback, service names, transfer/status and ownership semantics are resolved. Do not
make DDI/JIT or broad device enumeration prerequisites for baseline install/refresh.
Keep LocalDevVPN external and user-managed. [G04](#g04), [G05](#g05), [M02](#m02), [V01](#v01), [V02](#v02), [V03](#v03)

## 23. Recommended byStore architecture

Use one small DeviceService adapter owning a connection actor/session generation and
the selected native gateway. UI receives a read model, not pointers/global singleton
access. Suggested operations: prepareSession(expectedDevice,recordRef,routeConfig),
transfer(job,artifact), install(job), refreshProfiles(job,profiles), reconcile(job) and
closeSession. These names are **proposed**, not existing Minimuxer symbols.

Keep separate state fields for record selected/parsed, route observed, endpoint
reachable, pairing authenticated, expected identity matched and per-service readiness.
Transitions should retain a typed failure and generation; old network/discovery
callbacks must not mutate a new session. A ready value should state which service and
device it establishes. Readiness probes and operations should use the same generation.

An external-VPN adapter only observes/open-links configuration and tests the required
route/peer/service contract. It does not embed NEPacketTunnelProvider or promise to
control another app's VPN lifecycle. Treat the source iOS 26.4/ipsec gate and the pinned
LocalDevVPN's packet-tunnel implementation as a validation question, not a reason to
silently invent an embedded provider.

Keep native errors as backend/domain/code/subcode/service/phase plus a redacted message.
Serialize connection invalidation with use; document every pointer as borrowed/owned/
consumed. Cancellation stops new steps, waits for safe native completion or closes an
owned cancellable connection; it must report “completion uncertain” when appropriate.
Do not free a handle solely because the Swift parent task was cancelled.

Retry discovery/read-only connection setup only for explicitly eligible errors and
within a bounded deadline. Retry profile/install mutations only after reconciling
partial effects or proving idempotence. Transfer receipts should bind job, backend,
device generation, staged path and content identity; refresh should retain per-profile
results. Redacted diagnostics should identify the failed phase without exporting
pairing/private-key/profile contents.

Inject a fake gateway, endpoint resolver and clock for deterministic tests. Keep
installation and profile-refresh interfaces separate so refresh does not acquire an
unnecessary dependency on signing/archiving. Add optional developer features after
the baseline device matrix passes. No architecture was implemented in this task.

```mermaid
flowchart LR
    UI["byStore UI and jobs"] --> DS["Proposed DeviceService actor"]
    DS --> State["Explicit state and session generation"]
    DS --> Route["External VPN observer and endpoint probes"]
    Route --> VPN["Separate LocalDevVPN app"]
    DS --> Gate["Qualified backend adapter"]
    Gate --> Native["Owned native service clients"]
    DS --> Results["Transfer receipt and per-profile results"]
    Native --> Device["Expected authenticated device"]
```

## 24. Compatibility limitations

No OS/device/backend combination was runtime-certified here. Matrix §9 describes
source reachability, not a supported-device list. In particular:

- Deployment target iOS 14 does not prove newer RP/debug services exist there; README
  “iOS 27+ wireless” text is not an API-level compatibility guarantee.
- lib RP code exists but normal startup has verified guards blocking it. Its debug,
  wipe, dump and file scopes differ materially even beyond that blocker.
- localVPN endpoint discovery selects IPv4-only utun candidates; a healthy IPv6/
  dual-stack tunnel or manual override can still miss that path. RemoteServer needs
  direct service reachability, not merely an HTTP server URL.
- Source iOS 26.4+ non-RP readiness requires ipsec in addition to utun. The pinned
  LocalDevVPN implements a packet tunnel; universal compatibility is Unverified.
- Cellular/EMProxy/background behavior is optional app policy and separately needs
  testing. A NWPath or app UI “connected” state is not native service authorization.
- Simulator wrappers synthesize/no-op device operations; simulator success is not
  pairing/install/refresh acceptance.
- Matching source tags/checksums, Swift compilation or TCP success cannot substitute
  for native ABI, peer trust, service-result and physical-device evidence. [M00](#m00), [M02](#m02), [M05](#m05), [A03](#a03), [G04](#g04), [G05](#g05), [V02](#v02)

## 25. Unresolved questions

1. Which source, toolchain, Cargo features, TLS backend and component licenses exactly
   produced each distributed XCFramework? Are all consumed native signatures/ownership
   contracts identical to the checked-out source?
2. How does each supported OS/protocol behave with external LocalDevVPN, particularly
   the utun/ipsec policy branch and discovered route shape? Which negotiated service
   addresses/ports remain reachable through it?
3. Is lib's alternate MCInstall service advertised/accepted, and what changes are
   needed to make ordinary RP bootstrap, identity verification and strict replies valid?
4. What peer-authentication guarantees remain in each active native TLS/RP build,
   given the inspected verifier branches? How is expected device identity enforced?
5. Which native clients/tunnels can safely overlap or be invalidated? How can bounded
   cancellation/deadlines be implemented without freeing in-use pointers?
6. Does the proxy bind on non-loopback interfaces, how long do accepted connections
   survive stop, and can raw pairing material be requested outside the intended client?
7. Which exact native phase produces the historical BrokenPipe, who closes first,
   and which endpoint/trust/TLS/concurrency hypothesis fits runtime evidence?
8. What observable state distinguishes accepted profiles, partial/uncertain installs,
   self-update interruption and successful launch after process termination?
9. How should profile identifiers, diagnostics export paths, DDI caches and remote
   staging be validated/cleaned without destructive generic recovery?

These are deferred assurance gates, not missing descriptions of the inspected Swift
control flow. Dedicated native-library/internal/license audits remain separate tasks.

## 26. Proposed runtime validation tests

**Not executed.** These require a separately authorized implementation/device test
task. Use synthetic records for parser/FFI-negative tests and a user-approved test
device/identity for live work; preserve existing credentials/installation/trust state.

| Test | Evidence / acceptance criterion |
|---|---|
| Parser fixtures | Missing/wrong types, ambiguous records, arrays, corrupt keys/certs, large data; recognized shape never becomes authenticated state |
| Lifecycle unit contracts | Concurrent start/stop/reinitialize, gateway replacement, failure rollback, old-generation callback rejection; deterministic terminal states |
| FFI ownership | Native error injection for provider/connect/parse/list paths; allocator-correct release, no leaks/use-after-free; callbacks retained exactly until completion |
| Concurrency/cancellation | Serialized versus overlapping RP/native operations, endpoint change during call, cancelled transfer/mount; no freed in-use handle and explicit uncertain outcome |
| External VPN matrix | Supported OS × protocol × backend × WiFi/cellular × route shape; verify expected peer and all negotiated service ports without embedded VPN |
| Identity/trust | Valid/wrong/stale record, reachable wrong endpoint and cached identity fallback; mutation prohibited until expected live identity is authenticated |
| Proxy isolation | Verify bound interfaces and unauthenticated/mismatched record requests; framing/slow-client limits; stop drains clients, start cancellation completes |
| Installation | IPA versus directory, small/large files, short writes, interrupted upload/install, lost final reply, duplicate job/same-bundle concurrency; stage/result reconciliation |
| Profile refresh | Main + extensions, invalid/mismatched/expired profile, failure after first profile, missing/wrong Status; independent profile/launch readback and accurate expiration |
| BrokenPipe | Redacted native phase/code trace and socket timing; one variable at a time across endpoint, trust, route, TLS/features and concurrency; no assumed cause/reset |
| App lifecycle | Foreground/background/suspension/termination, self-update, VPN restart and network transition; no promise based only on heartbeat/status subject |
| Optional capabilities | DDI signature/provenance/cache, debug/PID, House Arrest scope, actual wipe behavior and sensitive profile export; kept outside baseline acceptance |
| Supply chain | Verify existing release archive hash/build metadata and full licenses in a separate task; compare ABI/features against pinned sources |

Existing EMProxy integration tests require listeners/native proxy and one expects a
configured WireGuard VPN. They are not safe static validation commands for this task.
The proposed negative tests do not currently exist merely because this table lists
them. No test fixtures, source tests or project setup were created. [T01](#t01)

## 27. Mermaid architecture and sequence diagrams

Diagrams are embedded beside the relevant contracts: architecture §5, initialization
§6, installation §13, profile refresh §14, BrokenPipe decision tree §19 and proposed
byStore adapter §23. They use flowchart/sequenceDiagram syntax with quoted flowchart
labels and balanced blocks. Syntax was manually reviewed; **no Mermaid renderer was
executed**, so rendering was not validated.

## 28. Source reference index

Evidence IDs below resolve to exact pinned source paths. Line anchors identify entry
points; statements often depend on surrounding functions, not only the anchored line.
Local paths are relative to `/Users/bubu/Dev/other/byStore`. Native sources establish
the consumed boundary only; they do not certify the released binary or complete native
implementation. No source content was changed.

### M00

- [ref/SideStore/Dependencies/minimuxer/Package.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Package.swift#L1).
- [ref/SideStore/Dependencies/minimuxer/Package.resolved](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Package.resolved#L1).
- [ref/SideStore/Dependencies/minimuxer/README.md](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/README.md#L1).
- [ref/SideStore/Dependencies/minimuxer/LICENSE](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/LICENSE#L1).
- [ref/SideStore/Dependencies/minimuxer/.gitignore](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/.gitignore#L1).

### C00

- [ref/SideStore/Dependencies/minimuxer/Common/Package.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/Package.swift#L1).

### G00

- [ref/SideStore/Dependencies/minimuxer/DeviceGateway/Package.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/Package.swift#L1).

### M01

- [ref/SideStore/Dependencies/minimuxer/Sources/MinimuxerApi.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerApi.swift#L87) — [`MinimuxerAPI` L87](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerApi.swift#L87), [`MinimuxerParams` L147](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerApi.swift#L147), [`GatewayBackend` L148](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerApi.swift#L148), [`Minimuxer` L178](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerApi.swift#L178), [`set` L170](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerApi.swift#L170), [`createInstance` L250](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerApi.swift#L250).

### M02

- [ref/SideStore/Dependencies/minimuxer/Sources/MinimuxerImpl.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerImpl.swift#L19) — [`MinimuxerImpl` L19](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerImpl.swift#L19), [`isReady` L65](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerImpl.swift#L65), [`runWithChecks` L223](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerImpl.swift#L223), [`start` L288](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerImpl.swift#L288), [`stop` L318](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerImpl.swift#L318), [`restart` L350](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerImpl.swift#L350), [`installProvisioningProfile` L471](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerImpl.swift#L471), [`sendIpaAfc` L421](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerImpl.swift#L421).

### M03

- [ref/SideStore/Dependencies/minimuxer/Sources/DeviceProvider.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/DeviceProvider.swift#L12) — [`DeviceProvider` L12](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/DeviceProvider.swift#L12).

### M04

- [ref/SideStore/Dependencies/minimuxer/Sources/Services/DeviceEndpoint.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/DeviceEndpoint.swift#L13) — [`DeviceEndpoint` L13](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/DeviceEndpoint.swift#L13).

### M05

- [ref/SideStore/Dependencies/minimuxer/Sources/Services/DeviceConnectionManager.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/DeviceConnectionManager.swift#L13) — [`DeviceConnectionManager` L13](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/DeviceConnectionManager.swift#L13).

### M06

- [ref/SideStore/Dependencies/minimuxer/Sources/Services/NetworkObserverService.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/NetworkObserverService.swift#L12) — [`NetworkObserverService` L12](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/NetworkObserverService.swift#L12).

### M07

- [ref/SideStore/Dependencies/minimuxer/Sources/Services/NetworkIfaceScanner.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/NetworkIfaceScanner.swift#L589) — [`NetworkIfaceScanner` L589](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/NetworkIfaceScanner.swift#L589).

### M08

- [ref/SideStore/Dependencies/minimuxer/Sources/Services/UsbmuxdProxyServer.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/UsbmuxdProxyServer.swift#L15) — [`UsbmuxdProxyServer` L15](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/UsbmuxdProxyServer.swift#L15), [`start` L53](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/UsbmuxdProxyServer.swift#L53), [`stop` L108](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/UsbmuxdProxyServer.swift#L108).

### M09

- [ref/SideStore/Dependencies/minimuxer/Sources/Types/RawPacket.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Types/RawPacket.swift#L12) — [`RawPacket` L12](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Types/RawPacket.swift#L12).

### M10

- [ref/SideStore/Dependencies/minimuxer/Sources/EMProxyImpl.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/EMProxyImpl.swift#L57) — [`EMProxyImpl` L57](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/EMProxyImpl.swift#L57), [`start` L87](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/EMProxyImpl.swift#L87), [`stop` L120](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/EMProxyImpl.swift#L120).

### M11

- [ref/SideStore/Dependencies/minimuxer/Sources/Services/WirelessPairService.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/WirelessPairService.swift#L15) — [`WirelessPairService` L15](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/WirelessPairService.swift#L15), [`start` L37](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/WirelessPairService.swift#L37), [`trigger` L104](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/WirelessPairService.swift#L104), [`stop` L169](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/WirelessPairService.swift#L169).

### M12

- [ref/SideStore/Dependencies/minimuxer/Sources/Services/Mounter.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/Mounter.swift#L14) — [`Mounter` L14](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/Mounter.swift#L14).

### M13

- [ref/SideStore/Dependencies/minimuxer/Sources/Services/HeartbeatService.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/HeartbeatService.swift#L13) — [`HeartbeatService` L13](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/HeartbeatService.swift#L13).

### M14

- [ref/SideStore/Dependencies/minimuxer/Sources/MinimuxerError.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerError.swift#L22) — [`MinimuxerError` L22](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerError.swift#L22), [`isVPNDrop` L132](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerError.swift#L132), [`isRetryable` L141](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerError.swift#L141), [`asMinimuxerError` L145](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerError.swift#L145).

### M15

- [ref/SideStore/Dependencies/minimuxer/Sources/MinimuxerInternalError.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerInternalError.swift#L11) — [`MinimuxerInternalError` L11](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerInternalError.swift#L11).

### G01

- [ref/SideStore/Dependencies/minimuxer/DeviceGateway/DeviceGatewayAPI.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/DeviceGatewayAPI.swift#L26) — [`DeviceGatewayAPI` L26](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/DeviceGatewayAPI.swift#L26).

### G02

- [ref/SideStore/Dependencies/minimuxer/DeviceGateway/BaseDeviceGateway.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/BaseDeviceGateway.swift#L17) — [`BaseDeviceGateway` L17](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/BaseDeviceGateway.swift#L17), [`stop` L98](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/BaseDeviceGateway.swift#L98), [`cleanup` L91](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/BaseDeviceGateway.swift#L91).

### G03

- [ref/SideStore/Dependencies/minimuxer/DeviceGateway/DeviceGatewayError.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/DeviceGatewayError.swift#L11) — [`DeviceGatewayError` L11](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/DeviceGatewayError.swift#L11).

### G04

- [ref/SideStore/Dependencies/minimuxer/DeviceGateway/idevice/IdeviceGateway.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L36) — [`IdeviceGateway` L36](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L36), [`syncStart` L141](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L141), [`syncFetchUDID` L639](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L639), [`syncGetLockdownValue` L643](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L643), [`performWithEitherService` L624](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L624), [`performWithTcpService` L550](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L550), [`performWithService` L332](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L332), [`syncInstallProvisioningProfile` L718](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L718), [`syncsendIpaAfc` L789](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L789), [`syncInstallIpa` L843](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L843), [`syncsendAppBundleAfc` L867](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L867), [`syncInstallAppBundle` L947](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L947), [`syncDumpProfiles` L1289](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1289).

### G05

- [ref/SideStore/Dependencies/minimuxer/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L75) — [`LibimobiledeviceGateway` L75](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L75), [`DeviceService` L60](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L60), [`verifyInitialized` L134](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L134), [`syncStart` L375](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L375), [`syncFetchUDID` L405](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L405), [`withRSDService` L261](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L261), [`syncInstallProvisioningProfile` L632](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L632), [`syncsendIpaAfc` L859](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L859), [`syncInstallIpa` L926](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L926), [`syncsendAppBundleAfc` L969](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L969), [`syncInstallAppBundle` L1084](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L1084), [`rsdAfcRecvResponse` L790](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L790).

### C01

- [ref/SideStore/Dependencies/minimuxer/Common/PairingFile.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/PairingFile.swift#L97) — [`PairingFileParser` L97](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/PairingFile.swift#L97), [`PairingFile` L11](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/PairingFile.swift#L11).

### C02

- [ref/SideStore/Dependencies/minimuxer/Common/PairingProtocol.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/PairingProtocol.swift#L35) — [`PairingProtocol` L35](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/PairingProtocol.swift#L35).

### C03

- [ref/SideStore/Dependencies/minimuxer/Common/MinimuxerConstants.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/MinimuxerConstants.swift#L11) — [`MinimuxerConstants` L11](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/MinimuxerConstants.swift#L11).

### C04

- [ref/SideStore/Dependencies/minimuxer/Common/FFIDispatcher.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/FFIDispatcher.swift#L15) — [`withFFIDispatch` L15](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/FFIDispatcher.swift#L15), [`matchingPriority` L35](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/FFIDispatcher.swift#L35).

### C05

- [ref/SideStore/Dependencies/minimuxer/Common/ConcurrencyUtils.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/ConcurrencyUtils.swift#L11) — [`ConcurrencyUtils` L11](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/ConcurrencyUtils.swift#L11).

### C06

- [ref/SideStore/Dependencies/minimuxer/Common/NetworkUtils.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/NetworkUtils.swift#L11) — [`NetworkUtils` L11](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/NetworkUtils.swift#L11), [`testTCP` L13](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/NetworkUtils.swift#L13).

### C07

- [ref/SideStore/Dependencies/minimuxer/Common/TCPAcceptor.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/TCPAcceptor.swift#L11) — [`TCPAcceptor` L11](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/TCPAcceptor.swift#L11).

### T01

- [ref/SideStore/Dependencies/minimuxer/Tests/EMProxyTests.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Tests/EMProxyTests.swift#L47) — [`testEMProxyWireGuardDeviceHandshake` L47](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Tests/EMProxyTests.swift#L47), [`testEMProxyWireGuardServerHandshake_v040` L115](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Tests/EMProxyTests.swift#L115).

### M16

- [ref/SideStore/Dependencies/minimuxer/Sources/MinimuxerLogging.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerLogging.swift#L46) — [`debugLog` L46](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerLogging.swift#L46), [`verboseLog` L55](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerLogging.swift#L55), [`setLogging` L21](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerLogging.swift#L21).
- [ref/SideStore/Dependencies/minimuxer/Common/MinimuxerCommonLogging.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/MinimuxerCommonLogging.swift#L40) — [`debugLog` L40](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/MinimuxerCommonLogging.swift#L40), [`verboseLog` L49](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/MinimuxerCommonLogging.swift#L49), [`setLogging` L19](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/MinimuxerCommonLogging.swift#L19).
- [ref/SideStore/Dependencies/minimuxer/DeviceGateway/DeviceGatewayLogging.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/DeviceGatewayLogging.swift#L40) — [`debugLog` L40](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/DeviceGatewayLogging.swift#L40), [`verboseLog` L49](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/DeviceGatewayLogging.swift#L49), [`setLogging` L19](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/DeviceGatewayLogging.swift#L19).

### D01

- [ref/sources/idevice/ffi/src/provider.rs](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/provider.rs#L43) — [`idevice_tcp_provider_new` L43](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/provider.rs#L43), [`idevice_provider_free` L84](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/provider.rs#L84).

### D02

- [ref/sources/idevice/ffi/src/lockdown.rs](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/lockdown.rs#L32) — [`lockdownd_connect` L32](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/lockdown.rs#L32), [`lockdownd_start_session` L140](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/lockdown.rs#L140).

### D03

- [ref/sources/idevice/idevice/src/services/lockdown.rs](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/idevice/src/services/lockdown.rs#L243) — [`start_session` L243](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/idevice/src/services/lockdown.rs#L243), [`connect` L52](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/idevice/src/services/lockdown.rs#L52).

### D04

- [ref/sources/idevice/idevice/src/lib.rs](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/idevice/src/lib.rs#L341) — [`send_plist` L341](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/idevice/src/lib.rs#L341), [`start_session` L651](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/idevice/src/lib.rs#L651).
- [ref/sources/idevice/idevice/src/sni.rs](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/idevice/src/sni.rs#L22) — [`NoServerNameVerification` L22](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/idevice/src/sni.rs#L22), [`verify_server_cert` L33](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/idevice/src/sni.rs#L33).

### D05

- [ref/sources/idevice/ffi/src/errors.rs](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/errors.rs#L18) — [`idevice_error_free` L18](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/errors.rs#L18), [`ffi_err` L31](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/errors.rs#L31), [`IdeviceFfiError` L7](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/errors.rs#L7), [`IdeviceError` L37](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/errors.rs#L37).
- [ref/sources/idevice/ffi/src/lib.rs](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/lib.rs#L189) — [`ffi_err` L189](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/lib.rs#L189), [`IdeviceFfiError` L359](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/lib.rs#L359), [`IdeviceError` L422](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/lib.rs#L422).
- [ref/sources/idevice/idevice/src/lib.rs](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/idevice/src/lib.rs#L99) — [`IdeviceError` L99](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/idevice/src/lib.rs#L99).

### D06

- [ref/sources/idevice/ffi/src/installation_proxy.rs](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/installation_proxy.rs#L241) — [`installation_proxy_install` L241](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/installation_proxy.rs#L241), [`installation_proxy_get_apps` L141](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/installation_proxy.rs#L141).

### D07

- [ref/sources/idevice/idevice/src/services/installation_proxy.rs](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/idevice/src/services/installation_proxy.rs#L131) — [`install` L131](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/idevice/src/services/installation_proxy.rs#L131), [`watch_completion` L414](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/idevice/src/services/installation_proxy.rs#L414).

### D08

- [ref/sources/idevice/ffi/src/misagent.rs](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/misagent.rs#L30) — [`misagent_connect` L30](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/misagent.rs#L30), [`misagent_install` L108](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/misagent.rs#L108).

### D09

- [ref/sources/idevice/idevice/src/services/misagent.rs](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/idevice/src/services/misagent.rs#L17) — [`MisagentClient` L17](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/idevice/src/services/misagent.rs#L17), [`install` L74](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/idevice/src/services/misagent.rs#L74).

### D10

- [ref/sources/idevice/ffi/src/afc.rs](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/afc.rs#L36) — [`afc_client_connect` L36](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/afc.rs#L36), [`afc_file_write` L836](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/afc.rs#L836).

### D11

- [ref/sources/idevice/ffi/src/lib.rs](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/lib.rs#L126) — [`run_sync` L126](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/lib.rs#L126), [`run_sync_local` L142](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/lib.rs#L142), [`LOCAL_RUNTIME` L115](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/lib.rs#L115), [`GLOBAL_RUNTIME` L107](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/lib.rs#L107).

### D12

- [ref/sources/RemotePairingKit/Package.swift](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/Package.swift#L1).
- [ref/sources/RemotePairingKit/LICENSE](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/LICENSE#L1).
- [ref/sources/RemotePairingKit/include/rppairing/rppairing.h](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/include/rppairing/rppairing.h#L27) — [`rppairing_client_new` L27](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/include/rppairing/rppairing.h#L27), [`rppairing_client_free` L28](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/include/rppairing/rppairing.h#L28), [`rppairing_pair_verify` L34](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/include/rppairing/rppairing.h#L34).
- [ref/sources/RemotePairingKit/include/rppairing/rppairing_types.h](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/include/rppairing/rppairing_types.h#L1).
- [ref/sources/RemotePairingKit/include/rppairing/rppairing_file.h](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/include/rppairing/rppairing_file.h#L1).
- [ref/sources/RemotePairingKit/src/rppairing.cpp](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing.cpp#L133) — [`rppairing_client_new` L133](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing.cpp#L133), [`rppairing_client_free` L150](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing.cpp#L150), [`rppairing_pair_verify` L167](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing.cpp#L167).
- [ref/sources/RemotePairingKit/src/rppairing_rsd.cpp](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing_rsd.cpp#L1).
- [ref/sources/idevice/ffi/src/tunnel_provider.rs](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/tunnel_provider.rs#L327) — [`tunnel_create_rppairing_with_options` L327](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/tunnel_provider.rs#L327).
- [ref/sources/idevice/ffi/src/adapter.rs](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/adapter.rs#L1).
- [ref/sources/idevice/ffi/src/rsd.rs](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/rsd.rs#L521) — [`rsd_handshake_free` L521](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/rsd.rs#L521).
- [ref/sources/idevice/ffi/src/core_device_proxy.rs](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/core_device_proxy.rs#L353) — [`adapter_free` L353](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/core_device_proxy.rs#L353).

- [ref/sources/idevice/ffi/src/tunnel_provider.rs — `get_pin` L458](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/tunnel_provider.rs#L458) — copies callback string without releasing the caller allocation.

### D13

- [ref/sources/libimobiledevice-xcframework/src/lockdown.c](https://github.com/SideStore/libimobiledevice-xcframework/blob/0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a/src/lockdown.c#L699) — [`lockdownd_client_new_with_handshake` L699](https://github.com/SideStore/libimobiledevice-xcframework/blob/0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a/src/lockdown.c#L699).
- [ref/sources/libimobiledevice-xcframework/src/idevice.c](https://github.com/SideStore/libimobiledevice-xcframework/blob/0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a/src/idevice.c#L1).
- [ref/sources/libimobiledevice-xcframework/src/installation_proxy.c](https://github.com/SideStore/libimobiledevice-xcframework/blob/0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a/src/installation_proxy.c#L657) — [`instproxy_install` L657](https://github.com/SideStore/libimobiledevice-xcframework/blob/0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a/src/installation_proxy.c#L657).
- [ref/sources/libimobiledevice-xcframework/src/misagent.c](https://github.com/SideStore/libimobiledevice-xcframework/blob/0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a/src/misagent.c#L134) — [`misagent_install` L134](https://github.com/SideStore/libimobiledevice-xcframework/blob/0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a/src/misagent.c#L134), [`MISAGENT_SERVICE_NAME` L115](https://github.com/SideStore/libimobiledevice-xcframework/blob/0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a/src/misagent.c#L115).
- [ref/sources/libimobiledevice-xcframework/include/libimobiledevice/misagent.h](https://github.com/SideStore/libimobiledevice-xcframework/blob/0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a/include/libimobiledevice/misagent.h#L102) — [`misagent_install` L102](https://github.com/SideStore/libimobiledevice-xcframework/blob/0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a/include/libimobiledevice/misagent.h#L102), [`MISAGENT_SERVICE_NAME` L35](https://github.com/SideStore/libimobiledevice-xcframework/blob/0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a/include/libimobiledevice/misagent.h#L35).
- [ref/sources/libimobiledevice-xcframework/include/libimobiledevice/installation_proxy.h](https://github.com/SideStore/libimobiledevice-xcframework/blob/0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a/include/libimobiledevice/installation_proxy.h#L235) — [`instproxy_install` L235](https://github.com/SideStore/libimobiledevice-xcframework/blob/0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a/include/libimobiledevice/installation_proxy.h#L235).
- [ref/sources/libimobiledevice-xcframework/Dependencies/libusbmuxd/src/libusbmuxd.c](https://github.com/libimobiledevice/libusbmuxd/blob/93eb168bf6b07472d17781328c21df0c60300524/src/libusbmuxd.c#L1672) — [`usbmuxd_read_pair_record` L1672](https://github.com/libimobiledevice/libusbmuxd/blob/93eb168bf6b07472d17781328c21df0c60300524/src/libusbmuxd.c#L1672).

### D14

- [ref/sources/em_proxy/src/lib.rs](https://github.com/SideStore/em_proxy/blob/6e117e140ca7cff4ff106bdefa18147552a0e592/src/lib.rs#L232) — [`start_emotional_damage` L232](https://github.com/SideStore/em_proxy/blob/6e117e140ca7cff4ff106bdefa18147552a0e592/src/lib.rs#L232), [`stop_emotional_damage` L268](https://github.com/SideStore/em_proxy/blob/6e117e140ca7cff4ff106bdefa18147552a0e592/src/lib.rs#L268).
- [ref/sources/em_proxy/Cargo.toml](https://github.com/SideStore/em_proxy/blob/6e117e140ca7cff4ff106bdefa18147552a0e592/Cargo.toml#L1).
- [ref/sources/em_proxy/Cargo.lock](https://github.com/SideStore/em_proxy/blob/6e117e140ca7cff4ff106bdefa18147552a0e592/Cargo.lock#L1).
- [ref/sources/em_proxy/LICENSE](https://github.com/SideStore/em_proxy/blob/6e117e140ca7cff4ff106bdefa18147552a0e592/LICENSE#L1).

### D15

- [ref/sources/ZIPFoundation/Package.swift](https://github.com/weichsel/ZIPFoundation/blob/22787ffb59de99e5dc1fbfe80b19c97a904ad48d/Package.swift#L1).
- [ref/sources/ZIPFoundation/LICENSE](https://github.com/weichsel/ZIPFoundation/blob/22787ffb59de99e5dc1fbfe80b19c97a904ad48d/LICENSE#L1).
- [ref/sources/ZIPFoundation/Sources/ZIPFoundation/FileManager+ZIP.swift](https://github.com/weichsel/ZIPFoundation/blob/22787ffb59de99e5dc1fbfe80b19c97a904ad48d/Sources/ZIPFoundation/FileManager%2BZIP.swift#L1).

### D16

- [ref/sources/OpenSSL/Package.swift](https://github.com/krzyzanowskim/OpenSSL/blob/fdc9231384f37f053dffe058fd6dfc6c5072dae5/Package.swift#L1).
- [ref/sources/OpenSSL/LICENSE.txt](https://github.com/krzyzanowskim/OpenSSL/blob/fdc9231384f37f053dffe058fd6dfc6c5072dae5/LICENSE.txt#L1).

### D17

- [ref/sources/idevice/Cargo.toml](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/Cargo.toml#L1).
- [ref/sources/idevice/Cargo.lock](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/Cargo.lock#L1).
- [ref/sources/idevice/ffi/Cargo.toml](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/Cargo.toml#L1).
- [ref/sources/idevice/LICENSE.txt](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/LICENSE.txt#L1).

### D18

- [ref/sources/libimobiledevice-xcframework/COPYING.LESSER](https://github.com/SideStore/libimobiledevice-xcframework/blob/0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a/COPYING.LESSER#L1).
- [ref/sources/libimobiledevice-xcframework/COPYING](https://github.com/SideStore/libimobiledevice-xcframework/blob/0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a/COPYING#L1).
- [ref/sources/libimobiledevice-xcframework/.gitmodules](https://github.com/SideStore/libimobiledevice-xcframework/blob/0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a/.gitmodules#L1).

### V01

- [ref/external-apps/LocalDevVPN/LocalDevVPN/Constants.swift](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LocalDevVPN/Constants.swift#L1).

### V02

- [ref/external-apps/LocalDevVPN/TunnelProv/PacketTunnelProvider.swift](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/TunnelProv/PacketTunnelProvider.swift#L21) — [`PacketTunnelProvider` L21](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/TunnelProv/PacketTunnelProvider.swift#L21), [`startTunnel` L25](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/TunnelProv/PacketTunnelProvider.swift#L25).

### V03

- [ref/external-apps/LocalDevVPN/LocalDevVPN/ContentView.swift](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LocalDevVPN/ContentView.swift#L1).
- [ref/external-apps/LocalDevVPN/LICENSE](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LICENSE#L1).

### A01

- [ref/SideStore/AltStore/AppDelegate.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/AppDelegate.swift#L77) — [`application` L77](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/AppDelegate.swift#L77).

### A02

- [ref/SideStore/SideStore/AppBootManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/AppBootManager.swift#L107) — [`performBootSequence` L107](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/AppBootManager.swift#L107), [`startMinimuxer` L33](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/AppBootManager.swift#L33).

### A03

- [ref/SideStore/SideStore/Core/DeviceApi/MinimuxerWrapper.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L18) — [`syncMinimuxerBackendFromUserDefaults` L18](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L18), [`withRemotePairingRetry` L131](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L131), [`bindConnectionConfig` L160](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L160), [`minimuxerStart` L251](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L251), [`ensureMinimuxerReady` L207](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L207), [`fetchUDID` L361](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L361).

### A04

- [ref/SideStore/SideStore/Views/Settings/Advanced/Connection/ConnectionConfig.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Connection/ConnectionConfig.swift#L12) — [`ConnectionConfig` L12](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Connection/ConnectionConfig.swift#L12).

### A05

- [ref/SideStore/SideStore/Core/Pairing/PairingFileManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Pairing/PairingFileManager.swift#L77) — [`fetchPairingFile` L77](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Pairing/PairingFileManager.swift#L77), [`savePairingFile` L106](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Pairing/PairingFileManager.swift#L106).

### A06

- [ref/SideStore/SideStore/Core/Operations/PipelineRunner.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineRunner.swift#L28) — [`PipelineRunner` L28](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineRunner.swift#L28).
- [ref/SideStore/SideStore/Core/Operations/OperationStepDefinition.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/OperationStepDefinition.swift#L1).

### A07

- [ref/SideStore/SideStore/Core/Operations/PipelineOperations/SendAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/SendAppOperation.swift#L16) — [`execute` L16](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/SendAppOperation.swift#L16).

### A08

- [ref/SideStore/SideStore/Core/Operations/PipelineOperations/InstallAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/InstallAppOperation.swift#L25) — [`execute` L25](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/InstallAppOperation.swift#L25), [`installApp` L62](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/InstallAppOperation.swift#L62).

### A09

- [ref/SideStore/SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift#L15) — [`execute` L15](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift#L15).

### A10

- [ref/SideStore/SideStore/Core/Operations/StandaloneOperations/InjectBatchProfilesOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/InjectBatchProfilesOperation.swift#L27) — [`execute` L27](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/InjectBatchProfilesOperation.swift#L27).

### A11

- [ref/SideStore/SideStore/Core/Shortcuts/CellularRefreshManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Shortcuts/CellularRefreshManager.swift#L159) — [`waitForMinimuxerReady` L159](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Shortcuts/CellularRefreshManager.swift#L159), [`turnOffDataIfNeeded` L176](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Shortcuts/CellularRefreshManager.swift#L176).

### A12

- [ref/SideStore/SideStore/Core/Bonjour/BonjourDiscoveryManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Bonjour/BonjourDiscoveryManager.swift#L761) — [`resolveFirstService` L761](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Bonjour/BonjourDiscoveryManager.swift#L761).

### A13

- [ref/SideStore/SideStore/Views/Onboarding/OnboardingView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Onboarding/OnboardingView.swift#L326) — [`LocalDevVPNStep` L326](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Onboarding/OnboardingView.swift#L326).

### A14

- [ref/SideStore/SideStore/Core/DeviceApi/EMProxyWrapper.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/EMProxyWrapper.swift#L12) — [`startEMProxy` L12](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/EMProxyWrapper.swift#L12), [`stopEMProxy` L44](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/EMProxyWrapper.swift#L44).

### A15

- [ref/SideStore/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift#L90) — [`fetchMetrics` L90](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift#L90), [`observeMetrics` L141](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift#L141).

### A16

- [ref/SideStore/SideStore/Views/Settings/Advanced/PairingFile/WirelessPair/WirelessPairViewModel.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/PairingFile/WirelessPair/WirelessPairViewModel.swift#L487) — [`startPairing` L487](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/PairingFile/WirelessPair/WirelessPairViewModel.swift#L487), [`triggerPairing` L544](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/PairingFile/WirelessPair/WirelessPairViewModel.swift#L544), [`stopPairing` L531](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/PairingFile/WirelessPair/WirelessPairViewModel.swift#L531).

### A17

- [ref/SideStore/SideStore/Views/Settings/Advanced/Connection/ConnectionConfigView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Connection/ConnectionConfigView.swift#L57) — [`ConnectionConfigView` L57](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Connection/ConnectionConfigView.swift#L57).

### A18

- [ref/SideStore/SideStore/Views/Settings/Advanced/PairingFile/PairingFileManagementViewModel.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/PairingFile/PairingFileManagementViewModel.swift#L17) — [`PairingFileManagementViewModel` L17](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/PairingFile/PairingFileManagementViewModel.swift#L17).

### A19

- [ref/SideStore/SideStore/Core/Auth/Flows/DeviceRegistrationFlow.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Auth/Flows/DeviceRegistrationFlow.swift#L18) — [`DeviceRegistrationFlow` L18](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Auth/Flows/DeviceRegistrationFlow.swift#L18).

### A20

- [ref/SideStore/SideStore/Core/Operations/StandaloneOperations/EnableJITOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/EnableJITOperation.swift#L30) — [`execute` L30](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/EnableJITOperation.swift#L30).

### A21

- [ref/SideStore/SideStore/Core/Operations/StandaloneOperations/DeactivateAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/DeactivateAppOperation.swift#L22) — [`execute` L22](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/DeactivateAppOperation.swift#L22).

### A22

- [ref/SideStore/SideStore/Core/Operations/PipelineOperations/UninstallAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/UninstallAppOperation.swift#L14) — [`execute` L14](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/UninstallAppOperation.swift#L14).

### A23

- [ref/SideStore/SideStore/Views/Settings/Diagnostics/DeveloperOptionsView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Diagnostics/DeveloperOptionsView.swift#L25) — [`DeveloperOptionsView` L25](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Diagnostics/DeveloperOptionsView.swift#L25).

### A24

- [ref/SideStore/AltStore/My Apps/MyAppsViewController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/My%20Apps/MyAppsViewController.swift#L36) — [`MyAppsViewController` L36](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/My%20Apps/MyAppsViewController.swift#L36).

### A25

- [ref/SideStore/AltStore/Intents/Legacy/IntentHandler.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Intents/Legacy/IntentHandler.swift#L13) — [`IntentHandler` L13](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Intents/Legacy/IntentHandler.swift#L13).

<a id="a26"></a>

### A26 — Complete tracked SideStore search inventory

Direct imports, including model/UI-only consumers (no Dependencies or build caches):

| Pinned source | Exact import lines |
|---|---|
| [ref/SideStore/AltStore/Core/Extensions/UserDefaults+AltStore.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Extensions/UserDefaults%2BAltStore.swift#L10) | `import Minimuxer` L10; `import MinimuxerCommon` L11 |
| [ref/SideStore/SideStore/AppBootManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/AppBootManager.swift#L11) | `import Minimuxer` L11 |
| [ref/SideStore/SideStore/AppConstants.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/AppConstants.swift#L11) | `import Minimuxer` L11 |
| [ref/SideStore/SideStore/Core/Auth/Flows/DeviceRegistrationFlow.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Auth/Flows/DeviceRegistrationFlow.swift#L12) | `import Minimuxer` L12 |
| [ref/SideStore/SideStore/Core/Bonjour/BonjourDiscoveryManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Bonjour/BonjourDiscoveryManager.swift#L12) | `import Minimuxer` L12 |
| [ref/SideStore/SideStore/Core/DeviceApi/EMProxyWrapper.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/EMProxyWrapper.swift#L10) | `import Minimuxer` L10 |
| [ref/SideStore/SideStore/Core/DeviceApi/MinimuxerWrapper.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L10) | `import Minimuxer` L10; `import MinimuxerCommon` L11 |
| [ref/SideStore/SideStore/Core/Pairing/PairingFileManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Pairing/PairingFileManager.swift#L11) | `import MinimuxerCommon` L11 |
| [ref/SideStore/SideStore/Core/Shortcuts/CellularRefreshManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Shortcuts/CellularRefreshManager.swift#L11) | `import Minimuxer` L11 |
| [ref/SideStore/SideStore/DeepLinks/FileImportHandler.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/DeepLinks/FileImportHandler.swift#L10) | `import MinimuxerCommon` L10 |
| [ref/SideStore/SideStore/Views/Onboarding/OnboardingView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Onboarding/OnboardingView.swift#L9) | `import Minimuxer` L9 |
| [ref/SideStore/SideStore/Views/Settings/Advanced/Connection/ConnectionConfigView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Connection/ConnectionConfigView.swift#L11) | `import Minimuxer` L11 |
| [ref/SideStore/SideStore/Views/Settings/Advanced/PairingFile/PairingFileDetailView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/PairingFile/PairingFileDetailView.swift#L10) | `import MinimuxerCommon` L10 |
| [ref/SideStore/SideStore/Views/Settings/Advanced/PairingFile/PairingFileManagementView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/PairingFile/PairingFileManagementView.swift#L11) | `import MinimuxerCommon` L11 |
| [ref/SideStore/SideStore/Views/Settings/Advanced/PairingFile/PairingFileManagementViewModel.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/PairingFile/PairingFileManagementViewModel.swift#L14) | `import MinimuxerCommon` L14 |
| [ref/SideStore/SideStore/Views/Settings/Advanced/PairingFile/PairingViewController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/PairingFile/PairingViewController.swift#L11) | `import MinimuxerCommon` L11 |
| [ref/SideStore/SideStore/Views/Settings/Advanced/PairingFile/WirelessPair/WirelessPairTargetDialog.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/PairingFile/WirelessPair/WirelessPairTargetDialog.swift#L10) | `import Minimuxer` L10 |
| [ref/SideStore/SideStore/Views/Settings/Advanced/PairingFile/WirelessPair/WirelessPairViewModel.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/PairingFile/WirelessPair/WirelessPairViewModel.swift#L13) | `import Minimuxer` L13 |
| [ref/SideStore/SideStore/Views/Settings/Advanced/UserCustomizations/UserCustomizationsView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/UserCustomizations/UserCustomizationsView.swift#L10) | `import Minimuxer` L10 |
| [ref/SideStore/SideStore/Views/Settings/Diagnostics/DeveloperOptionsView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Diagnostics/DeveloperOptionsView.swift#L18) | `import MinimuxerCommon` L18 |
| [ref/SideStore/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckView.swift#L10) | `import Minimuxer` L10 |
| [ref/SideStore/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift#L10) | `import Minimuxer` L10 |

Wrapper/direct-facade lexical references below include declarations and enum/UI names.
They are a reproducible search inventory, **not** a claim every token is a device call.
In particular operation enum removeApp occurrences are not a direct native-wrapper call.
Operational caller semantics are established by the reviewed bodies in §21.

| Pinned source | Matched names and source lines |
|---|---|
| [ref/SideStore/AltStore/AppDelegate.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/AppDelegate.swift#L130) | `syncMinimuxerBackendFromUserDefaults` [L130](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/AppDelegate.swift#L130); `minimuxerSetLogging` [L134](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/AppDelegate.swift#L134) |
| [ref/SideStore/AltStore/Intents/Legacy/IntentHandler.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Intents/Legacy/IntentHandler.swift#L43) | `isMinimuxerReady` [L43](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Intents/Legacy/IntentHandler.swift#L43), [L87](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Intents/Legacy/IntentHandler.swift#L87) |
| [ref/SideStore/AltStore/Managing Apps/AppManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Managing%20Apps/AppManager.swift#L642) | `removeApp` [L642](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Managing%20Apps/AppManager.swift#L642), [L644](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Managing%20Apps/AppManager.swift#L644), [L647](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Managing%20Apps/AppManager.swift#L647), [L652](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Managing%20Apps/AppManager.swift#L652), [L797](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Managing%20Apps/AppManager.swift#L797), [L814](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Managing%20Apps/AppManager.swift#L814), [L848](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Managing%20Apps/AppManager.swift#L848) |
| [ref/SideStore/AltStore/My Apps/MyAppsViewController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/My%20Apps/MyAppsViewController.swift#L146) | `isMinimuxerReady` [L146](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/My%20Apps/MyAppsViewController.swift#L146); `minimuxerStatusPublisher` [L149](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/My%20Apps/MyAppsViewController.swift#L149); `removeApp` [L1446](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/My%20Apps/MyAppsViewController.swift#L1446) |
| [ref/SideStore/AltStore/Settings/SettingsViewController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Settings/SettingsViewController.swift#L719) | `minimuxerSetLogging` [L719](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Settings/SettingsViewController.swift#L719) |
| [ref/SideStore/SideStore/AppBootManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/AppBootManager.swift#L39) | `startEMProxy` [L39](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/AppBootManager.swift#L39); `minimuxerStart` [L43](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/AppBootManager.swift#L43); `fetchUDID` [L47](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/AppBootManager.swift#L47), [L48](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/AppBootManager.swift#L48), [L49](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/AppBootManager.swift#L49), [L53](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/AppBootManager.swift#L53), [L57](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/AppBootManager.swift#L57) |
| [ref/SideStore/SideStore/Core/Auth/Flows/DeviceRegistrationFlow.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Auth/Flows/DeviceRegistrationFlow.swift#L55) | `safeFetchUDID` [L55](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Auth/Flows/DeviceRegistrationFlow.swift#L55) |
| [ref/SideStore/SideStore/Core/DeviceApi/EMProxyWrapper.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/EMProxyWrapper.swift#L12) | `startEMProxy` [L12](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/EMProxyWrapper.swift#L12), [L13](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/EMProxyWrapper.swift#L13), [L14](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/EMProxyWrapper.swift#L14), [L17](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/EMProxyWrapper.swift#L17), [L21](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/EMProxyWrapper.swift#L21), [L38](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/EMProxyWrapper.swift#L38); `bindConnectionConfig` [L25](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/EMProxyWrapper.swift#L25); `minimuxer facade` [L33](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/EMProxyWrapper.swift#L33), [L36](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/EMProxyWrapper.swift#L36), [L52](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/EMProxyWrapper.swift#L52); `stopEMProxy` [L44](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/EMProxyWrapper.swift#L44), [L45](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/EMProxyWrapper.swift#L45), [L46](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/EMProxyWrapper.swift#L46), [L49](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/EMProxyWrapper.swift#L49), [L54](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/EMProxyWrapper.swift#L54) |
| [ref/SideStore/SideStore/Core/DeviceApi/MinimuxerWrapper.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L18) | `syncMinimuxerBackendFromUserDefaults` [L18](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L18); `minimuxer facade` [L41](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L41), [L53](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L53), [L136](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L136), [L145](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L145), [L153](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L153), [L184](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L184), [L195](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L195), [L199](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L199), [L204](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L204), [L246](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L246), [L256](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L256), [L261](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L261), [L272](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L272), [L283](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L283), [L295](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L295), [L307](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L307), [L319](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L319), [L331](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L331), [L343](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L343), [L355](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L355), [L374](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L374), [L397](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L397), [L414](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L414), [L432](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L432), [L446](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L446), [L454](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L454), [L464](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L464), [L511](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L511), [L518](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L518), [L526](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L526), [L533](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L533), [L541](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L541), [L548](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L548), [L560](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L560), [L589](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L589), [L617](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L617); `minimuxerPairingProtocol` [L52](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L52); `minimuxerStatusPublisher` [L152](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L152); `bindConnectionConfig` [L160](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L160), [L195](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L195), [L255](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L255), [L258](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L258); `getDeviceConnectionMode` [L198](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L198); `isMinimuxerReady` [L202](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L202), [L215](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L215); `ensureMinimuxerReady` [L207](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L207), [L386](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L386), [L403](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L403), [L420](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L420), [L438](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L438); `reinitializePairingData` [L239](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L239), [L240](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L240), [L242](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L242), [L244](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L244), [L246](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L246); `minimuxerStart` [L251](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L251), [L252](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L252), [L254](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L254), [L259](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L259); `minimuxerStop` [L266](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L266), [L267](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L267), [L269](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L269), [L271](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L271), [L485](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L485); `installProvisioningProfiles` [L276](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L276), [L277](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L277), [L279](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L279), [L281](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L281); `removeProvisioningProfile` [L288](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L288), [L289](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L289), [L291](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L291), [L293](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L293), [L295](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L295); `removeApp` [L300](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L300), [L301](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L301), [L303](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L303), [L305](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L305), [L307](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L307); `sendIpaAfc` [L312](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L312), [L313](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L313), [L315](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L315), [L317](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L317), [L319](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L319); `sendAppBundleAfc` [L324](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L324), [L325](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L325), [L327](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L327), [L329](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L329), [L331](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L331); `installIPA` [L336](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L336), [L337](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L337), [L339](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L339), [L341](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L341); `installAppBundle` [L348](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L348), [L349](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L349), [L351](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L351), [L353](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L353), [L355](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L355); `fetchUDID` [L361](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L361), [L362](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L362), [L364](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L364), [L369](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L369), [L372](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L372), [L374](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L374), [L387](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L387); `safeFetchUDID` [L385](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L385); `debugApp` [L390](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L390), [L391](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L391), [L393](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L393), [L395](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L395), [L397](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L397), [L404](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L404); `safeDebugApp` [L402](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L402); `attachDebugger` [L407](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L407), [L408](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L408), [L410](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L410), [L412](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L412), [L414](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L414), [L421](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L421); `safeAttachDebugger` [L419](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L419); `dumpProfiles` [L424](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L424), [L425](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L425), [L427](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L427), [L430](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L430), [L432](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L432), [L439](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L439); `safeDumpProfiles` [L437](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L437); `minimuxerSetLogging` [L442](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L442), [L443](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L443), [L444](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L444); `minimuxerGetDeviceProbeTimeout` [L450](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L450); `minimuxerSetDeviceProbeTimeout` [L458](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L458), [L459](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L459), [L460](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L460); `minimuxerSwitchPairingProtocol` [L475](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L475), [L476](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L476), [L477](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L477); `wirelessPairing` [L622](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L622) |
| [ref/SideStore/SideStore/Core/Operations/AppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/AppOperation.swift#L25) | `removeApp` [L25](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/AppOperation.swift#L25), [L41](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/AppOperation.swift#L41), [L67](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/AppOperation.swift#L67), [L99](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/AppOperation.swift#L99) |
| [ref/SideStore/SideStore/Core/Operations/OperationStep.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/OperationStep.swift#L28) | `removeApp` [L28](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/OperationStep.swift#L28), [L66](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/OperationStep.swift#L66) |
| [ref/SideStore/SideStore/Core/Operations/OperationStepDefinition.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/OperationStepDefinition.swift#L243) | `removeApp` [L243](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/OperationStepDefinition.swift#L243), [L245](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/OperationStepDefinition.swift#L245), [L248](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/OperationStepDefinition.swift#L248), [L253](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/OperationStepDefinition.swift#L253), [L274](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/OperationStepDefinition.swift#L274), [L275](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/OperationStepDefinition.swift#L275), [L325](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/OperationStepDefinition.swift#L325) |
| [ref/SideStore/SideStore/Core/Operations/PipelineExecutor.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineExecutor.swift#L232) | `removeApp` [L232](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineExecutor.swift#L232) |
| [ref/SideStore/SideStore/Core/Operations/PipelineOperations/InstallAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/InstallAppOperation.swift#L189) | `installIPA` [L189](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/InstallAppOperation.swift#L189); `installAppBundle` [L191](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/InstallAppOperation.swift#L191) |
| [ref/SideStore/SideStore/Core/Operations/PipelineOperations/PreflightChecksOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/PreflightChecksOperation.swift#L69) | `removeApp` [L69](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/PreflightChecksOperation.swift#L69) |
| [ref/SideStore/SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift#L51) | `installProvisioningProfiles` [L51](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift#L51) |
| [ref/SideStore/SideStore/Core/Operations/PipelineOperations/SendAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/SendAppOperation.swift#L40) | `sendIpaAfc` [L40](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/SendAppOperation.swift#L40); `sendAppBundleAfc` [L43](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/SendAppOperation.swift#L43) |
| [ref/SideStore/SideStore/Core/Operations/PipelineOperations/UninstallAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/UninstallAppOperation.swift#L42) | `removeApp` [L42](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/UninstallAppOperation.swift#L42) |
| [ref/SideStore/SideStore/Core/Operations/PipelineRunner.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineRunner.swift#L148) | `ensureMinimuxerReady` [L148](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineRunner.swift#L148) |
| [ref/SideStore/SideStore/Core/Operations/StandaloneOperations/BackgroundRefreshAppsOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/BackgroundRefreshAppsOperation.swift#L68) | `startEMProxy` [L68](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/BackgroundRefreshAppsOperation.swift#L68) |
| [ref/SideStore/SideStore/Core/Operations/StandaloneOperations/DeactivateAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/DeactivateAppOperation.swift#L66) | `removeProvisioningProfile` [L66](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/DeactivateAppOperation.swift#L66) |
| [ref/SideStore/SideStore/Core/Operations/StandaloneOperations/EnableJITOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/EnableJITOperation.swift#L96) | `safeDebugApp` [L96](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/EnableJITOperation.swift#L96); `safeFetchUDID` [L140](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/EnableJITOperation.swift#L140) |
| [ref/SideStore/SideStore/Core/Operations/StandaloneOperations/InjectBatchProfilesOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/InjectBatchProfilesOperation.swift#L47) | `installProvisioningProfiles` [L47](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/InjectBatchProfilesOperation.swift#L47) |
| [ref/SideStore/SideStore/Core/Pairing/PairingFileManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Pairing/PairingFileManager.swift#L30) | `minimuxerPairingProtocol` [L30](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Pairing/PairingFileManager.swift#L30) |
| [ref/SideStore/SideStore/Core/Shortcuts/CellularRefreshManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Shortcuts/CellularRefreshManager.swift#L39) | `minimuxer facade` [L39](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Shortcuts/CellularRefreshManager.swift#L39), [L163](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Shortcuts/CellularRefreshManager.swift#L163), [L164](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Shortcuts/CellularRefreshManager.swift#L164), [L181](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Shortcuts/CellularRefreshManager.swift#L181) |
| [ref/SideStore/SideStore/Views/Settings/Advanced/Connection/ConnectionConfigView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Connection/ConnectionConfigView.swift#L84) | `minimuxer facade` [L84](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Connection/ConnectionConfigView.swift#L84), [L105](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Connection/ConnectionConfigView.swift#L105), [L136](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Connection/ConnectionConfigView.swift#L136), [L295](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Connection/ConnectionConfigView.swift#L295), [L334](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Connection/ConnectionConfigView.swift#L334); `syncMinimuxerBackendFromUserDefaults` [L341](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Connection/ConnectionConfigView.swift#L341); `fetchUDID` [L342](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Connection/ConnectionConfigView.swift#L342); `bindConnectionConfig` [L344](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Connection/ConnectionConfigView.swift#L344) |
| [ref/SideStore/SideStore/Views/Settings/Advanced/DeveloperServices/Devices/DevicesListView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/DeveloperServices/Devices/DevicesListView.swift#L229) | `safeFetchUDID` [L229](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/DeveloperServices/Devices/DevicesListView.swift#L229) |
| [ref/SideStore/SideStore/Views/Settings/Advanced/PairingFile/PairingFileManagementViewModel.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/PairingFile/PairingFileManagementViewModel.swift#L181) | `minimuxerSwitchPairingProtocol` [L181](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/PairingFile/PairingFileManagementViewModel.swift#L181) |
| [ref/SideStore/SideStore/Views/Settings/Advanced/PairingFile/WirelessPair/WirelessPairViewModel.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/PairingFile/WirelessPair/WirelessPairViewModel.swift#L132) | `minimuxer facade` [L132](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/PairingFile/WirelessPair/WirelessPairViewModel.swift#L132), [L191](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/PairingFile/WirelessPair/WirelessPairViewModel.swift#L191); `wirelessPairing` [L135](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/PairingFile/WirelessPair/WirelessPairViewModel.swift#L135), [L146](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/PairingFile/WirelessPair/WirelessPairViewModel.swift#L146), [L156](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/PairingFile/WirelessPair/WirelessPairViewModel.swift#L156), [L157](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/PairingFile/WirelessPair/WirelessPairViewModel.swift#L157), [L498](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/PairingFile/WirelessPair/WirelessPairViewModel.swift#L498), [L533](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/PairingFile/WirelessPair/WirelessPairViewModel.swift#L533), [L560](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/PairingFile/WirelessPair/WirelessPairViewModel.swift#L560) |
| [ref/SideStore/SideStore/Views/Settings/Advanced/UserCustomizations/UserCustomizationsView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/UserCustomizations/UserCustomizationsView.swift#L1075) | `syncMinimuxerBackendFromUserDefaults` [L1075](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/UserCustomizations/UserCustomizationsView.swift#L1075) |
| [ref/SideStore/SideStore/Views/Settings/Auth/AccountVerificationRow.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Auth/AccountVerificationRow.swift#L177) | `fetchUDID` [L177](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Auth/AccountVerificationRow.swift#L177) |
| [ref/SideStore/SideStore/Views/Settings/Diagnostics/DeveloperOptionsView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Diagnostics/DeveloperOptionsView.swift#L127) | `minimuxerSetLogging` [L127](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Diagnostics/DeveloperOptionsView.swift#L127); `minimuxerSetDeviceProbeTimeout` [L429](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Diagnostics/DeveloperOptionsView.swift#L429), [L441](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Diagnostics/DeveloperOptionsView.swift#L441); `minimuxerGetDeviceProbeTimeout` [L687](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Diagnostics/DeveloperOptionsView.swift#L687); `safeDumpProfiles` [L696](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Diagnostics/DeveloperOptionsView.swift#L696); `startEMProxy` [L837](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Diagnostics/DeveloperOptionsView.swift#L837); `stopEMProxy` [L855](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Diagnostics/DeveloperOptionsView.swift#L855) |
| [ref/SideStore/SideStore/Views/Settings/Diagnostics/OperationsLoggingControlView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Diagnostics/OperationsLoggingControlView.swift#L29) | `removeApp` [L29](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Diagnostics/OperationsLoggingControlView.swift#L29) |
| [ref/SideStore/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift#L91) | `minimuxer facade` [L91](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift#L91), [L92](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift#L92), [L93](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift#L93), [L94](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift#L94), [L95](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift#L95), [L96](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift#L96), [L97](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift#L97), [L108](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift#L108), [L120](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift#L120), [L122](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift#L122), [L124](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift#L124), [L125](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift#L125), [L126](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift#L126), [L127](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift#L127), [L150](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift#L150), [L170](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift#L170), [L207](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift#L207), [L214](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift#L214); `fetchUDID` [L123](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift#L123); `minimuxerStatusPublisher` [L158](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/TechyThings/HealthCheck/HealthCheckViewModel.swift#L158) |

### Native symbol reference inventory

Includes concrete calls and function references passed to generic service helpers,
not just expressions followed by parentheses. Conditional/optional branches are included.
Types/constants can share these prefixes; this is source evidence, not proof every symbol
was executed or certified against the released binary.

#### IDevice and plist

- [`adapter_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L117).
- [`afc_client_connect`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L794).
- [`afc_client_connect_rsd`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L793).
- [`afc_client_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L795).
- [`afc_file_close`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L824).
- [`afc_file_info_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L2228).
- [`afc_file_open`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L814).
- [`afc_file_read_data_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L2206).
- [`afc_file_read_entire`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L2196).
- [`afc_file_write`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L830).
- [`afc_get_file_info`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L2219).
- [`afc_list_directory`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L2155).
- [`afc_make_directory`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L802).
- [`afc_remove_path`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L2267).
- [`debug_proxy_connect_rsd`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1240).
- [`debug_proxy_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1200).
- [`debug_proxy_new`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1179).
- [`debug_proxy_send_command`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1065).
- [`debug_proxy_set_argv`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1210).
- [`debugserver_command_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1062).
- [`debugserver_command_new`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1060).
- [`heartbeat_client_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1351).
- [`heartbeat_connect`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1350).
- [`heartbeat_connect_rsd`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1349).
- [`heartbeat_get_marco`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1354).
- [`heartbeat_send_polo`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1362).
- [`house_arrest_client_connect`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L2126).
- [`house_arrest_client_connect_rsd`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L2125).
- [`house_arrest_vend_container`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L2130).
- [`idevice_data_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1761).
- [`idevice_error_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L63).
- [`idevice_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1165).
- [`idevice_init_logger`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L137).
- [`idevice_pairing_file_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L94).
- [`idevice_pairing_file_from_bytes`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L181).
- [`idevice_provider_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L525).
- [`idevice_provider_get_pairing_file`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1523).
- [`idevice_sockaddr`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L433).
- [`idevice_stream_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1184).
- [`idevice_string_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L499).
- [`idevice_tcp_provider_new`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L587).
- [`idevice_to_stream`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1168).
- [`idevice_usbmuxd_addr_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L475).
- [`idevice_usbmuxd_connect_to_device`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1155).
- [`idevice_usbmuxd_connection_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L480).
- [`idevice_usbmuxd_default_addr_new`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L452).
- [`idevice_usbmuxd_device_get_device_id`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L495).
- [`idevice_usbmuxd_device_get_udid`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L494).
- [`idevice_usbmuxd_device_list_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L493).
- [`idevice_usbmuxd_get_devices`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L483).
- [`idevice_usbmuxd_new_default_connection`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L470).
- [`idevice_usbmuxd_tcp_addr_new`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L434).
- [`idevice_usbmuxd_unix_addr_new`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L443).
- [`image_mounter_connect`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1561).
- [`image_mounter_connect_rsd`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1408).
- [`image_mounter_copy_devices`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1623).
- [`image_mounter_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1408).
- [`image_mounter_mount_image`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1714).
- [`image_mounter_mount_personalized`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1583).
- [`image_mounter_mount_personalized_rsd`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1417).
- [`image_mounter_upload_image`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1693).
- [`installation_proxy_client_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L772).
- [`installation_proxy_connect`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L771).
- [`installation_proxy_connect_rsd`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L770).
- [`installation_proxy_get_apps`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L988).
- [`installation_proxy_install`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L854).
- [`installation_proxy_uninstall`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L776).
- [`lockdownd_client_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L659).
- [`lockdownd_connect`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L658).
- [`lockdownd_connect_rsd`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L657).
- [`lockdownd_get_value`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L690).
- [`lockdownd_start_service`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1100).
- [`lockdownd_start_session`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L675).
- [`misagent_client_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L724).
- [`misagent_connect`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L723).
- [`misagent_connect_rsd`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L722).
- [`misagent_copy_all`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1302).
- [`misagent_free_profiles`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1338).
- [`misagent_install`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L729).
- [`misagent_remove`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L753).
- [`pairable_host_accept_fd`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1899).
- [`pairable_host_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1877).
- [`pairable_host_prepare`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1855).
- [`plist_dict_get_item`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1012).
- [`plist_dict_set_item`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L961).
- [`plist_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L71).
- [`plist_get_string_val`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L43).
- [`plist_get_uint_val`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1402).
- [`plist_new_dict`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L959).
- [`plist_new_string`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L961).
- [`plist_to_xml`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1672).
- [`rp_pairing_file_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L92).
- [`rp_pairing_file_from_bytes`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L164).
- [`rp_pairing_file_generate`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1737).
- [`rp_pairing_file_to_bytes`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1750).
- [`rp_pairing_file_write`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1787).
- [`rppairing_pair_network`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L2042).
- [`rppairing_peer_device_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L1946).
- [`rsd_handshake_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L113).
- [`tunnel_create_rppairing`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L288).
- [`tunnel_create_rppairing_with_options`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L263).
- [`usbmuxd_provider_new`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift#L497).

#### libimobiledevice, RPK and OpenSSL

- [`ERR_error_string_n`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L54).
- [`ERR_get_error`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L51).
- [`OPENSSL_INIT_ADD_ALL_CIPHERS`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L86).
- [`OPENSSL_INIT_ADD_ALL_DIGESTS`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L86).
- [`OPENSSL_INIT_LOAD_CRYPTO_STRINGS`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L86).
- [`OPENSSL_INIT_LOAD_SSL_STRINGS`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L86).
- [`OPENSSL_init_crypto`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L92).
- [`OPENSSL_init_ssl`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L87).
- [`OSSL_PROVIDER_load`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L96).
- [`afc_client_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L903).
- [`afc_client_new`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L902).
- [`afc_dictionary_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L1312).
- [`afc_file_close`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L911).
- [`afc_file_open`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L907).
- [`afc_file_read`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L1349).
- [`afc_file_write`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L918).
- [`afc_get_file_info`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L1368).
- [`afc_make_directory`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L1035).
- [`afc_read_directory`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L1306).
- [`debugserver_client_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L1207).
- [`debugserver_client_new`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L1206).
- [`debugserver_client_send_command`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L1184).
- [`debugserver_client_t`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L1163).
- [`debugserver_command_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L1181).
- [`debugserver_command_new`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L1175).
- [`debugserver_command_t`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L1165).
- [`heartbeat_client_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L1270).
- [`heartbeat_client_new`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L1269).
- [`heartbeat_receive_with_timeout`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L1282).
- [`heartbeat_send`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L1276).
- [`house_arrest_client_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L1145).
- [`house_arrest_client_new`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L1144).
- [`house_arrest_get_result`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L1152).
- [`house_arrest_send_command`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L1147).
- [`idevice_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L333).
- [`idevice_new_with_options`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L329).
- [`idevice_set_debug_level`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L130).
- [`idevice_t`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L322).
- [`instproxy_client_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L748).
- [`instproxy_client_new`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L747).
- [`instproxy_install`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L962).
- [`instproxy_uninstall`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L750).
- [`lockdownd_client_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L345).
- [`lockdownd_client_new_with_handshake`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L341).
- [`lockdownd_client_t`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L338).
- [`lockdownd_get_value`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L439).
- [`lockdownd_service_descriptor_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L363).
- [`lockdownd_service_descriptor_t`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L353).
- [`lockdownd_start_service`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L359).
- [`misagent_client_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L649).
- [`misagent_client_new`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L648).
- [`misagent_copy_all`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L715).
- [`misagent_install`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L658).
- [`misagent_remove`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L683).
- [`mobile_image_mounter_client_t`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L596).
- [`mobile_image_mounter_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L471).
- [`mobile_image_mounter_lookup_image`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L474).
- [`mobile_image_mounter_mount_image`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L528).
- [`mobile_image_mounter_mount_image_with_options`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L615).
- [`mobile_image_mounter_new`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L470).
- [`plist_dict_get_item`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L480).
- [`plist_dict_set_item`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L603).
- [`plist_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L444).
- [`plist_get_string_val`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L447).
- [`plist_get_uint_val`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L1287).
- [`plist_new_data`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L602).
- [`plist_new_dict`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L597).
- [`plist_new_string`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L1121).
- [`plist_to_xml`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L723).
- [`rppairing_client_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L160).
- [`rppairing_client_new`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L156).
- [`rppairing_client_t`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L148).
- [`rppairing_connect_service_stream`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L273).
- [`rppairing_create_tunnel_listener`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L197).
- [`rppairing_get_encryption_key`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L206).
- [`rppairing_identity_from_plist`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L386).
- [`rppairing_pair_verify`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L163).
- [`rppairing_rsd_connect`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L253).
- [`rppairing_rsd_free`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L175).
- [`rppairing_rsd_get_service_port`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L266).
- [`rppairing_rsd_t`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L83).
- [`rppairing_service_stream_close`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L277).
- [`rppairing_service_stream_recv_exact`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L795).
- [`rppairing_service_stream_recv_plist`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L308).
- [`rppairing_service_stream_send_plist`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L299).
- [`rppairing_service_stream_send_raw`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L495).
- [`rppairing_service_stream_t`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L261).
- [`rppairing_set_debug_level`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L131).
- [`rppairing_tunnel_close`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L179).
- [`rppairing_tunnel_connect`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L215).
- [`rppairing_tunnel_t`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L81).

#### EMProxy

- [`set_log_callback`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/EMProxyImpl.swift#L73).
- [`start_emotional_damage`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/EMProxyImpl.swift#L95).
- [`stop_emotional_damage`](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/EMProxyImpl.swift#L123).

All 38 tracked files in the primary Minimuxer checkout are indexed above.
The inventory found 22 direct-import files and 34 lexical consumer files in tracked SideStore Swift source.

## 29. Final validation record

- Verified the primary Minimuxer revision and related source pins against REF before
  investigation. At completion, all 27 reference repositories/gitlinks retained their
  task-start HEADs and clean Git worktrees. Root remains dev at the recorded commit.
- Indexed all 38 tracked Minimuxer files, manifests, lockfile, license and test source.
  Cross-checked the integration matrix with actual SideStore bodies; the reproducible
  import/lexical inventory distinguishes operational calls from enum/model references.
- Validated local documentation files/anchors and pinned GitHub source links against
  local checkouts, including source-line bounds and 375 symbol anchors. This validates
  paths/pins/symbols locally, not remote HTTP availability or binary ABI equivalence.
- Confirmed all four declared artifact checksums match the inspected manifests.
  No released archive was downloaded or independently hashed in this task.
- Reviewed six Mermaid diagrams manually and checked block/quote/fence structure.
  No renderer was executed; rendered output remains unvalidated.
- Reviewed targeted REF/SIDESTORE diffs against task-start content and the new audit.
  git diff --check and the new file's whitespace check passed. SIDESIGN/CODESIGNKIT
  hashes are unchanged; pre-existing edits and .idea were preserved.
- This task changed only docs/ref/MINIMUXER.md, docs/REF.md and material clarifications
  in docs/ref/SIDESTORE.md. No source/reference modification, dependency resolution,
  build, runtime/device/network operation, credential/record access, commit or push.

**Result:** static source/integration audit complete. The unresolved questions and
proposed tests above remain explicit prerequisites for operational/security assurance.
