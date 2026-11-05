# libimobiledevice XCFramework: source and integration audit

## 1. Executive technical summary

The pinned `libimobiledevice-xcframework` checkout is a source distribution of the C
`libimobiledevice` library, not a small Swift wrapper. It includes device, Lockdown,
service, pairing, installation proxy, AFC, Misagent and other protocol implementations,
plus Cython bindings, command-line tools, documentation, and three git submodules:
`libplist`, `libimobiledevice-glue` and `libusbmuxd`. The XCFramework packaging recipe
statically merges those four libraries. It selects OpenSSL for TLS but obtains an
OpenSSL XCFramework separately; the native repository does not contain a built
`libimobiledevice.xcframework` in this checkout. See [repository layout and build
recipe](../../ref/sources/libimobiledevice-xcframework/justfile#L38-L65) and the
[pinned SwiftPM consumer](../../ref/SideStore/Dependencies/minimuxer/DeviceGateway/Package.swift#L40-L104).

Minimuxer’s C gateway is a real, separate backend, and SideStore defaults to the
`idevice` backend. The native path sets `USBMUXD_SOCKET_ADDRESS` to a local
Minimuxer listener. That listener supplies device-list and pairing-record metadata.
For a reported `ConnectionType=Network` device, libimobiledevice then opens TCP
directly to the advertised device address and service port; the listener does not
forward the service stream. The Swift gateway uses libimobiledevice for its Lockdown
path and uses RemotePairingKit plus hand-written RSD/AFC code for its Remote Pairing
path. [Minimuxer proxy](../../ref/SideStore/Dependencies/minimuxer/Sources/Services/UsbmuxdProxyServer.swift#L48-L105)
and [native network connection](../../ref/sources/libimobiledevice-xcframework/src/idevice.c#L519-L598).

The native Lockdown implementation has a materially different handshake from the
pinned IDevice path: it opens port `0xf27e`, sends QueryType, reads a pair record
through the usbmuxd interface, obtains HostID, optionally validates legacy pairing,
starts a Lockdown session using HostID and an optional SystemBUID, follows
`EnableSessionSSL`, and sends StopSession when the Lockdown client is freed. Its
OpenSSL path loads the pairing record’s RootCertificate and RootPrivateKey as the
client identity, but does not verify the peer certificate in that TLS session. This
does not establish a complete authentication bypass: device-side pairing, the
transport route and service checks remain
relevant. [Lockdown handshake](../../ref/sources/libimobiledevice-xcframework/src/lockdown.c#L615-L696),
[session startup and teardown](../../ref/sources/libimobiledevice-xcframework/src/lockdown.c#L316-L329),
and [OpenSSL setup](../../ref/sources/libimobiledevice-xcframework/src/idevice.c#L1204-L1368).

The gateway stages a prepared IPA or app bundle under `PublicStaging` with AFC, then
asks installation_proxy to install it. Its normal profile-only refresh calls
Misagent and does not upload or install an IPA. SideStore’s `refresh` pipeline
confirms this is a distinct operation from install/re-sign. Neither profile
installation nor service completion proves that SpringBoard displays or launches an
app. [Gateway transfer and install](../../ref/SideStore/Dependencies/minimuxer/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L859-L967)
and [SideStore refresh operation](../../ref/SideStore/SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift#L13-L68).

**Adoption verdict:** the static source audit is complete for the pinned integration
and the major native boundaries described below. Source confirms useful classic
Lockdown capabilities, but not physical-device compatibility, the released binary’s
correspondence to this source, or Remote Pairing readiness. For a minimal byStore
baseline, use one backend behind a byStore-owned interface; Option A, IDevice only,
is the least duplicative starting point in this inspected tree. Keep libimobiledevice
as a documented candidate, not an automatic fallback, until the binary, linking,
pairing, TLS, device-service and lifecycle checks in the
[runtime validation plan](#32-runtime-validation-plan-before-adoption).

## 2. Scope, revisions, and evidence language

This is a static source and integration audit. It did not build, test, resolve
packages, fetch files, contact a device, or make a network request. It did not modify
anything under `/ref`. Runtime, release-artifact correspondence, device behavior and
Apple service acceptance remain unverified.

| Component                    | Pinned revision                                                           | Audit use                                  |
|------------------------------|---------------------------------------------------------------------------|--------------------------------------------|
| libimobiledevice-xcframework | commit `0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a`; tag `1.4.0-ss-0f88f7b` | Native implementation and packaging recipe |
| libplist                     | `32428abacb909988e8e960a8845a6430b17b6a60`                                | Nested submodule                           |
| libimobiledevice-glue        | `da770a7687f35fbb981db4d7b47b1b032cd5c2c7`                                | Nested submodule                           |
| libusbmuxd                   | `93eb168bf6b07472d17781328c21df0c60300524`                                | Nested submodule                           |
| Minimuxer                    | `12be70dc2627307a16bfd2dc7a009080d5bec909`                                | Swift consumer and usbmuxd proxy           |
| SideStore                    | `cd260851ae99bf1fc946b123db24e89c8cd21dc6`                                | App-level install and refresh flow         |
| AltSideStore                 | `b71105e804ee3184ed840be27d7664a327cb989e`                                | Fork comparison                            |
| IDevice                      | `3e55c8486b2057e40c1f74aaaa1155c82341cf76`                                | Alternative backend comparison             |
| RemotePairingKit             | `e3f70d16c0c551540a533a39d540e78e5b0a60a8`                                | Separate RP tunnel/RSD path                |
| LocalDevVPN                  | `af3fd697803ada4ac2b8d518358f5ab0a534844c`                                | Network-route boundary                     |

**Evidence terms:** **Source-confirmed** means the pinned source implements or calls the
described operation. **Inferred** means the result follows from inspected control
flow, but was not executed. **Unverified** means runtime, binary or service evidence
is missing. **Not found** means a targeted search did not find the implementation
or consumer call.

The `/ref` tree is gitignored. Relative source links work in this audit checkout;
`/ref` is not part of a normal byStore commit. Pinned GitHub links for the central
sources are listed in [the source evidence index](#34-source-evidence-index) so the evidence remains identifiable
outside this local
checkout.

## 3. Repository structure

The native repository is an autoconf/automake C project with a C++ portion in its
vendored libplist dependency. Its top-level build covers `3rd_party`, `common`,
`src`, `include`, optional Cython bindings, tools and docs. It has source headers for
the primary device API and typed service APIs. The packaging recipe installs the
public headers from a macOS build slice and writes a module map; those generated
headers and the XCFramework do not exist in the source checkout.

| Layer                                             | Contents                                                                                                                              | Relevance                                                   |
|---------------------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------|-------------------------------------------------------------|
| `src/idevice.c`                                   | Device list, options, USB/network connection, I/O, TLS                                                                                | Core transport boundary                                     |
| `src/lockdown.c`                                  | QueryType, pairing, session, service start                                                                                            | Trust and service bootstrap                                 |
| `src/service.c` and `src/property_list_service.c` | Socket-backed services and length-prefixed plist messages                                                                             | Shared service protocol                                     |
| Typed service sources                             | `afc.c`, `installation_proxy.c`, `misagent.c`, `house_arrest.c`, `mobile_image_mounter.c`, `heartbeat.c`, `debugserver.c`, and others | Device workflows                                            |
| `common/userpref.c`                               | Pair-record, BUID and certificate support                                                                                             | Lockdown trust inputs                                       |
| `Dependencies/*`                                  | Three native submodules                                                                                                               | Parser, socket/thread portability, usbmux protocol          |
| `cython` and `tools`                              | Optional Python bindings and command-line utilities                                                                                   | Not included by the Swift gateway call path                 |
| `justfile`                                        | Multi-platform static archive and XCFramework packaging                                                                               | Reproducible build recipe, not proof of the released binary |

The top-level autoconf source also declares a `libtatsu-1.0 >= 1.0.3` pkg-config
requirement. The XCFramework recipe does not build a libtatsu submodule and injects
blank `libtatsu_CFLAGS` and `libtatsu_LIBS` values into configure. That is a source
build/configuration exception to resolve in a reproducible build; this audit did not
run configure or infer success from those assignments.
[configure requirements](../../ref/sources/libimobiledevice-xcframework/configure.ac#L27-L47)
and [recipe overrides](../../ref/sources/libimobiledevice-xcframework/justfile#L183-L208).

## 4. Dependency architecture

`libimobiledevice` uses `libusbmuxd` to discover devices and access pairing records,
`libplist` to parse and serialize protocol property lists, and
`libimobiledevice-glue` for sockets, threads, collections and portability. Its TLS
implementation is selected at configure time. The pinned `justfile` selects OpenSSL.
The Swift gateway also depends on RemotePairingKit’s `OpenSSL` product and `RPPairing`
product; the latter is a separate RP implementation, not code in libimobiledevice.

`just xcframework` merges static archives for libimobiledevice, libplist, glue and
libusbmuxd. It does not merge OpenSSL into that archive. The consumer manifest
declares the libimobiledevice binary target plus RemotePairingKit’s OpenSSL and
RPPairing products. This is a separate dependency edge that must link correctly in
the eventual app.

`libplist` provides XML and binary plist support. `libusbmuxd` supplies its own
protocol client and depends on glue and plist. Glue is a shared platform layer.
`3rd_party` contains bundled cryptographic/helper source. The pinned repository
contains root GPL-2.0 and LGPL-2.1 license texts; submodules and bundled components
have their own license files and file-level notices. This audit records those files,
but does not give a legal distribution opinion or establish that a downloaded
OpenSSL binary’s complete notices were included.

[Git submodules](../../ref/sources/libimobiledevice-xcframework/.gitmodules),
[configure dependency declarations](../../ref/sources/libimobiledevice-xcframework/configure.ac#L27-L47),
and [archive merge](../../ref/sources/libimobiledevice-xcframework/justfile#L211-L216).

## 5. Build and XCFramework packaging

The pinned `justfile` builds static slices for:

| Platform slice | Architecture(s) | Minimum target in recipe |
|----------------|-----------------|--------------------------|
| iOS device     | arm64           | iOS 13.0                 |
| iOS Simulator  | arm64, x86_64   | iOS Simulator 13.0       |
| tvOS device    | arm64           | tvOS 14.0                |
| tvOS Simulator | arm64, x86_64   | tvOS Simulator 14.0      |
| macOS          | arm64, x86_64   | macOS 11.0               |

The Swift package advertises iOS 14, macOS 11 and tvOS 14. The recipe has no
watchOS, visionOS or Catalyst slice. These are build-script declarations only; no
local artifact was inspected for architectures, symbols, minimum-version load
commands, module-map correctness or app-link success.

For each slice the recipe uses Xcode’s SDK and Clang, builds libplist, glue,
libusbmuxd and libimobiledevice, enables debug support, and creates a combined static
archive from the four libraries. It then uses lipo for simulator/macOS fat slices
and `xcodebuild -create-xcframework` for the final binary. It downloads
`OpenSSL.xcframework` version `3.6.2000` from a fixed GitHub release URL if absent.
The recipe contains no digest check for that downloaded archive. The SwiftPM binary
target separately declares a SHA-256 checksum for the libimobiledevice XCFramework
zip, but the source checkout does not prove that the released bytes came from this
exact source and toolchain.

The recipe disables libplist tests and tools during its build. CI builds the
XCFramework and packages it as an artifact; the workflow does not run device-service
integration tests. Its release job reuses the build artifact and writes an archive
checksum. No actual release binary, symbol map, SBOM or build attestation was
verified here.

[Slice/build steps](../../ref/sources/libimobiledevice-xcframework/justfile#L59-L216),
[OpenSSL fetch](../../ref/sources/libimobiledevice-xcframework/justfile#L91-L126),
[XCFramework assembly](../../ref/sources/libimobiledevice-xcframework/justfile#L38-L57),
[SwiftPM checksum and product dependencies](../../ref/SideStore/Dependencies/minimuxer/DeviceGateway/Package.swift#L35-L104),
and [CI packaging](../../ref/sources/libimobiledevice-xcframework/.github/workflows/ci.yml#L13-L40).

## 6. Public API inventory and actual consumer surface

The generated module map exports the primary device header, Lockdown and generic
service headers, plist/usbmux headers, and typed service headers including AFC,
installation proxy, Misagent, House Arrest, image mounter, heartbeat and debugserver.
It also exposes additional protocol families such as diagnostics relay, file relay,
mobile backup, mobile sync, notification proxy, preboard, restore, screenshot,
syslog and Web Inspector. Exported does not mean used by SideStore.

| API family                    | Public capability                                                                  | Direct gateway use                                                                      |
|-------------------------------|------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------|
| Device (`idevice.h`)          | Device lookup/list, device handles, connect/read/write/disconnect, SSL             | `idevice_new_with_options`, `idevice_free`, debug level; native internals do the rest   |
| Lockdown (`lockdown.h`)       | Query/GetValue, pair/validate/unpair, sessions, services                           | Handshake, GetValue, StartService, client and descriptor cleanup                        |
| Property-list/generic service | Plist framing and generic service streams                                          | Reached through typed clients; gateway does not directly call `property_list_service_*` |
| AFC (`afc.h`)                 | File and directory operations                                                      | Client lifecycle, mkdir, open/read/write/close, metadata and directory enumeration      |
| Installation proxy            | Browse, lookup, install, upgrade, uninstall, archive commands and status callbacks | Install and uninstall only                                                              |
| Misagent                      | Install, remove, copy, copy-all profiles                                           | Install, remove, copy-all                                                               |
| House Arrest                  | Vend app container/documents                                                       | Client lifecycle and VendContainer                                                      |
| Image mounter                 | Lookup and mount images                                                            | Lookup/mount APIs                                                                       |
| Heartbeat                     | Send and receive                                                                   | Used                                                                                    |
| Debugserver                   | Build/send commands                                                                | Used for attach/JIT operations                                                          |
| Other typed services          | Their service-specific APIs                                                        | Exported but no direct gateway call found                                               |

The direct native symbol inventory found in the gateway is:
`idevice_set_debug_level`, `idevice_new_with_options`, `idevice_free`;
`lockdownd_client_new_with_handshake`, `lockdownd_client_free`,
`lockdownd_get_value`, `lockdownd_start_service`,
`lockdownd_service_descriptor_free`; AFC client/file/directory functions;
`instproxy_client_new/free/install/uninstall`; Misagent client/copy/install/remove;
House Arrest client/command/result; image-mounter client/lookup/mount;
heartbeat client/send/receive; debugserver client/command/send; and plist node
creation, traversal, serialization and destruction. Remote Pairing calls prefixed
`rppairing_*` are from RemotePairingKit and are not native libimobiledevice calls.

[Module map](../../ref/sources/libimobiledevice-xcframework/justfile#L1-L35),
[gateway service/API declarations](../../ref/SideStore/Dependencies/minimuxer/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L56-L78),
and [gateway call-site inventory](../../ref/SideStore/Dependencies/minimuxer/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L321-L373).

## 7. Device discovery

`idevice_get_device_list_extended` asks libusbmuxd for devices and maps USB or
network records into libimobiledevice device-info objects. The simpler
`idevice_get_device_list` includes only USB devices. `idevice_new` uses default
lookup options, whereas this gateway explicitly calls
`idevice_new_with_options` with both `IDEVICE_LOOKUP_USBMUX` and
`IDEVICE_LOOKUP_NETWORK` and the pairing-record UDID.

The native API does not itself discover a Wi-Fi route from the iOS app. In the
Minimuxer integration, the fake usbmuxd server advertises one synthetic network
device: a nonzero handle, the pairing record UDID, a serialized sockaddr and a
network connection type. This is metadata sufficient for libusbmuxd’s lookup path;
it is not a USB tunnel. Device enumeration success does not establish TCP
reachability, valid Lockdown trust or service readiness.

[Extended and USB-only device list](../../ref/sources/libimobiledevice-xcframework/src/idevice.c#L305-L417),
[lookup options](../../ref/sources/libimobiledevice-xcframework/src/idevice.c#L473-L499),
and [synthetic network-device properties](../../ref/SideStore/Dependencies/minimuxer/Sources/Services/UsbmuxdProxyServer.swift#L200-L245).

## 8. Transport architecture

Native connection choice is keyed from the libusbmuxd record:

- USB handles use `usbmuxd_connect(handle, port)`.
- Network handles use the record’s sockaddr and call `socket_connect_addr` directly
  for the requested port.
- Reads/writes then operate on the connection’s socket or USB mux channel.
- Disconnect closes the channel and, when configured, tears down its TLS state.

The Swift gateway creates a native device from the synthetic network record. Thus its
Lockdown socket and service sockets connect to the device endpoint advertised by the
proxy, not to port 27015. The proxy is used for device/pair-record metadata. LocalDevVPN
is an optional route provider in the existing SideStore setup; it does not create
Lockdown records or translate Remote Pairing identities. The gateway’s separate RP
path uses RemotePairingKit’s tunnel and RSD service streams.

[USB versus network connection](../../ref/sources/libimobiledevice-xcframework/src/idevice.c#L519-L598),
[Minimuxer address conversion](../../ref/SideStore/Dependencies/minimuxer/Sources/Services/UsbmuxdProxyServer.swift#L247-L296),
and [LocalDevVPN packet-tunnel implementation](../../ref/external-apps/LocalDevVPN/TunnelProv/PacketTunnelProvider.swift#L21-L86).

## 9. libusbmuxd and Minimuxer’s metadata proxy

libusbmuxd reads `USBMUXD_SOCKET_ADDRESS` as either a Unix socket address or a
host:port override. The gateway declares `requiresUsbmuxd = true`. Minimuxer clears
the prior variable value and sets its configured address, currently the local
`127.0.0.1:27015` endpoint; the source does not restore a pre-existing value when
Minimuxer stops.

The proxy implements `ListDevices`, `Listen` acknowledgment, `ReadBUID` and
`ReadPairRecord`. It does not implement `Connect` or `SavePairRecord`. Its incoming
packet parser rejects frames smaller than the usbmux header and larger than the
configured maximum. Its listener is created with `NWListener(using: .tcp, on:)`;
despite the code comment saying it binds to loopback, this call does not specify an
explicit local endpoint. The actual interface scope is therefore not established by
source alone. The proxy returns raw pairing-file bytes to `ReadPairRecord` and a
BUID from `SystemBUID` or an all-zero fallback. That data path deserves an explicit
bind-scope and local-peer access check before production use.

For network records, libusbmuxd parses `ConnectionType` and `NetworkAddress` as a
sockaddr and the native library’s network branch opens TCP directly. The fake server
does not proxy that TCP stream. A future implementation must preserve this exact
distinction when debugging “usbmuxd connected” versus “device service connected.”

[Environment override and lifecycle](../../ref/SideStore/Dependencies/minimuxer/Sources/MinimuxerImpl.swift#L248-L315),
[proxy framing and listener creation](../../ref/SideStore/Dependencies/minimuxer/Sources/Services/UsbmuxdProxyServer.swift#L48-L105)
and [proxy message handlers](../../ref/SideStore/Dependencies/minimuxer/Sources/Services/UsbmuxdProxyServer.swift#L137-L245).
The native parser is in
[libusbmuxd.c](../../ref/sources/libimobiledevice-xcframework/Dependencies/libusbmuxd/src/libusbmuxd.c#L130-L180)
and [packet/list-device paths](../../ref/sources/libimobiledevice-xcframework/Dependencies/libusbmuxd/src/libusbmuxd.c#L245-L430).

## 10. Lockdown protocol and call order

For the native Lockdown branch, the wrapper’s source order is:

1. Parse the supplied pairing plist and set its protocol and raw bytes on the gateway.
2. Require a nonempty `UDID` and cache it.
3. Ask libusbmuxd to find a device using USBMUX or network lookup.
4. Open Lockdown at port `0xf27e` and send `QueryType`.
5. If the returned type is Lockdown, query `ProductVersion` and `DeviceClass` as needed.
6. Read the pair record through `usbmuxd_read_pair_record`. A missing record can
   trigger native Pair; a malformed record without HostID is rejected. Older device
   versions run ValidatePair and may attempt Pair if the host is not trusted.
7. Send `StartSession` with HostID; include SystemBUID only if the usbmuxd BUID read
   returned one. The gateway proxy derives that response from the imported plist or
   substitutes a zero UUID.
8. Check the StartSession result. If `EnableSessionSSL` is true, upgrade the
   Lockdown property-list connection to TLS. SessionID is recorded if present, but
   the native code logs that it is missing and does not reject that response solely
   for absence.
9. For each requested service, send `StartService`, parse its port and
   `EnableServiceSSL`, connect to that port, build the typed client and run the
   operation.
10. Free the typed client, descriptor, Lockdown client and device in reverse order.
    `lockdownd_client_free` attempts `StopSession` when a SessionID was captured.

This is the C library’s own handshake. It is not IDevice’s Rust Lockdown sequence,
and it is not the Remote Pairing/RSD protocol.

`lockdownd_start_service` can include an escrow bag only through the distinct
`lockdownd_start_service_with_escrow_bag` API. The normal gateway helper uses
`lockdownd_start_service`. Service-start errors are separate from the native
connection/handshake errors at the wrapper, but several lower-level socket errors
collapse to generic native error enums before Swift receives them. The returned 64-bit
plist port is assigned to a 16-bit field without an explicit range check.

One native generic-service nuance: `service_client_new` invokes service TLS setup
when the descriptor requests it, but does not propagate the return from
`service_enable_ssl` before returning a client. The typed gateway constructors use
that service path. This means client construction alone is not proof that service TLS
succeeded; subsequent protocol I/O and a device test must confirm it.

```mermaid
sequenceDiagram
    participant G as Swift gateway
    participant M as local usbmux metadata proxy
    participant D as device Lockdown
    participant S as device service
    G ->> M: ListDevices / select UDID
    M -->> G: NetworkAddress + SerialNumber
    G ->> D: TCP :0xf27e, QueryType
    D -->> G: Type / ProductVersion / DeviceClass
    G ->> M: ReadPairRecord(UDID)
    M -->> G: PairRecordData
    G ->> D: ValidatePair if required
    G ->> D: StartSession(HostID, optional SystemBUID)
    D -->> G: SessionID?, EnableSessionSSL?
    opt Session TLS requested
        G ->> D: TLS using pair-record identity
        D -->> G: TLS handshake result
    end
    G ->> D: StartService(name)
    D -->> G: Port, EnableServiceSSL?
    G ->> S: TCP to NetworkAddress:Port
    opt Service TLS requested
        G ->> S: TLS service upgrade
    end
    G ->> S: typed operation
    G ->> D: StopSession when Lockdown client is freed
```

[Gateway helpers and Start/GetValue flow](../../ref/SideStore/Dependencies/minimuxer/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L321-L456),
[native Lockdown initialization](../../ref/sources/libimobiledevice-xcframework/src/lockdown.c#L615-L696),
[handshake](../../ref/sources/libimobiledevice-xcframework/src/lockdown.c#L699-L790),
[session](../../ref/sources/libimobiledevice-xcframework/src/lockdown.c#L1158-L1245),
[service port and TLS fields](../../ref/sources/libimobiledevice-xcframework/src/lockdown.c#L1320-L1409),
and [service construction](../../ref/sources/libimobiledevice-xcframework/src/service.c#L59-L80).

## 11. Pairing and trust records

### 11.1 Ordinary Lockdown pairing

Minimuxer’s Lockdown parser requires the keys `WiFiMACAddress`, `SystemBUID`,
`RootPrivateKey`, `HostPrivateKey`, `HostID`, `RootCertificate`, `UDID`,
`EscrowBag`, `HostCertificate` and `DeviceCertificate`. It checks key presence,
not every value’s type or cryptographic validity. It stores the original parsed
plist and raw UTF-8 bytes. The C library retrieves the record through usbmuxd and
parses the returned bytes with libplist; it does not convert the imported record at
that boundary.

The pair record is not merely a UDID. Lockdown uses HostID and certificates, may use
the SystemBUID in StartSession, and the TLS path reads RootCertificate and
RootPrivateKey. EscrowBag is required by Minimuxer’s parser but is sent by the C
library only when callers use the escrow-specific StartService API. WiFiMACAddress
and DeviceCertificate are part of the imported record schema; whether each is
required for a particular service depends on the device operation.

If native pairing is attempted, libimobiledevice can generate a pair record from
the device public key, generate certificates/keys and HostID, and save the resulting
binary plist through usbmuxd. Minimuxer’s proxy does not implement SavePairRecord,
so that persistence path is not supplied by this proxy. The normal gateway imports
a record; it does not expose an explicit pair/unpair UI operation in this wrapper.

### 11.2 Remote Pairing and other formats

Remote Pairing is a separate identity format: Minimuxer requires `private_key`,
`public_key` and `identifier` and parses it with the Remote Pairing mode. It is not a
Lockdown pair record and does not provide the HostID/RootCertificate fields expected
by the C Lockdown handshake. The gateway passes this identity to RemotePairingKit
for pair verification, tunnel setup, RSD and service connections. No general
conversion from RP credentials to Lockdown trust material was found.

IDevice’s record handling is implemented in its separate Rust/C-ABI library and
gateway; its record structure and session semantics are documented in the
[IDevice audit](IDEVICE.md). LocalDevVPN transports packets and configures a network
tunnel; it does not produce or transform either pairing format. These formats must
not be treated as interchangeable.

[Minimuxer record parser](../../ref/SideStore/Dependencies/minimuxer/Common/PairingFile.swift#L18-L164),
[native pair record read/save and BUID](../../ref/sources/libimobiledevice-xcframework/common/userpref.c#L204-L213),
[native pair-record serialization](../../ref/sources/libimobiledevice-xcframework/common/userpref.c#L288-L345),
[Lockdown record fields](../../ref/sources/libimobiledevice-xcframework/src/lockdown.c#L800-L879)
and [pairing exchange/save behavior](../../ref/sources/libimobiledevice-xcframework/src/lockdown.c#L900-L1064).

## 12. TLS and cryptographic behavior

The `justfile` passes OpenSSL include and link flags and selects the OpenSSL branch
for this XCFramework recipe. The source also contains conditional GnuTLS and mbedTLS
branches; those are not the provider selected by this recipe.

In the OpenSSL branch, the code imports RootCertificate and RootPrivateKey from the
pair record, creates a TLS client context, sets security level 0 on supported
OpenSSL, uses TLS 1.0 as a minimum, and pins the maximum to TLS 1.0 for devices older
than iOS 10. It enables compatibility options for old peers and unexpected EOF.
It then installs the pair-record certificate and key as the local TLS identity and
runs the handshake. The code logs certificate/key load failures as warnings before
continuing to the handshake.

The OpenSSL path sets verify mode to 0. Its callback also always returns success,
but with verify mode disabled the callback does not establish peer verification.
The source therefore does not bind the remote TLS peer to a verified device
certificate in this path. Pair-record credentials still provide the client identity
expected by the device, and Lockdown/session/service policy remains in play. The
specific impact depends on network route, device protocol and what other identity
checks occur; static source does not prove an exploitable MITM or a complete
authentication bypass.

The service helper’s ignored `service_enable_ssl` error is a separate concern from
the Lockdown StartSession TLS path, which does propagate its SSL enable result.
Runtime validation must record both handshakes independently.

[OpenSSL selection](../../ref/sources/libimobiledevice-xcframework/configure.ac#L174-L237),
[certificate/key setup and peer verification](../../ref/sources/libimobiledevice-xcframework/src/idevice.c#L1120-L1123)
and [TLS configuration/handshake](../../ref/sources/libimobiledevice-xcframework/src/idevice.c#L1204-L1368).

## 13. libplist and property-list framing

libplist exposes opaque `plist_t` nodes for dictionaries, arrays, strings, integers,
booleans, data and other plist values. Insertion APIs transfer child-node ownership
to the containing object; copied nodes are independent. XML and binary encoders
return allocated C buffers; callers release them with `free`. Trees are released
with `plist_free`. String getters that allocate a C string also require `free`.
The gateway follows those rules for its common plist objects and returned strings.

`property_list_service` serializes XML or binary plists with a four-byte
big-endian length prefix. The receiver reads the header, allocates the announced
length, reads that payload, identifies `bplist00` or `<?xml`, and calls the matching
parser. The XML path replaces disallowed control bytes with spaces. Malformed or
unknown formats return a plist error; debug mode may log the raw bytes.

The libplist API takes a `uint32_t` input length and enforces a maximum nesting depth
of 512 in its XML and binary parsers. The inspected boundary has no independent
application-level byte cap before the property-list service allocates the announced
payload. A 32-bit API length and recursion cap are not a comprehensive resource
budget. The receive loop also does not validate that a successful body read made
progress, and it does not verify that the initial header read returned exactly four
bytes before interpreting it.

In Swift, use `plist_free` only for plist nodes and `free` for C buffers returned by
`plist_to_xml`, `plist_get_string_val`, AFC metadata dictionaries and debugserver
responses. Do not use Swift ARC to release opaque C values. The RP branch’s
`rppairing_service_stream_recv_plist` buffer is separately freed with `free` and then
parsed by Foundation’s plist serializer.

[Property-list send/receive](../../ref/sources/libimobiledevice-xcframework/src/property_list_service.c#L109-L260),
[plist format dispatch](../../ref/sources/libimobiledevice-xcframework/Dependencies/libplist/src/plist.c#L225-L300),
[depth limit](../../ref/sources/libimobiledevice-xcframework/Dependencies/libplist/src/plist.h#L54-L60),
[XML parser](../../ref/sources/libimobiledevice-xcframework/Dependencies/libplist/src/xplist.c#L1450-L1490)
and [binary parser](../../ref/sources/libimobiledevice-xcframework/Dependencies/libplist/src/bplist.c#L850-L930).

## 14. Installation proxy

The native installation_proxy API supports Browse, Lookup, LookupArchives, Install,
Upgrade, Uninstall, archive and status callbacks. With a status callback, the native
library uses an asynchronous status thread; with a nil callback, install/upgrade/
uninstall use the synchronous receive loop and return after a terminal result or
error. That makes the gateway’s nil-callback install calls blocking operations.

The gateway directly uses `instproxy_install` for a package staged on the device and
`instproxy_uninstall` for removal. It does not call Browse, Lookup, Upgrade, or an
enumeration API. Its normal IPA workflow passes `PublicStaging/{bundleID}.ipa` to AFC
first; install_proxy receives that path afterward. The separate app-bundle workflow
stages a directory tree under `PublicStaging/{bundleID}/{appName}` and sends
`PackageType=Developer`. The IPA install call passes nil client options.

The C library does not accept local IPA bytes through installation_proxy. Transfer,
staging, Install request, terminal status, SpringBoard visibility and app launch are
separate events. The wrapper does not observe SpringBoard visibility or launch.
Errors from C are surfaced as a broad Swift service error with a numeric native code;
native result details/progress are not exposed through a callback in this wrapper.

For Remote Pairing, the wrapper sends a plist request over the RemotePairingKit RSD
installation_proxy stream and loops until Complete or Error; this is not a call to
the C installation_proxy client.

[Native install/upgrade/uninstall](../../ref/sources/libimobiledevice-xcframework/src/installation_proxy.c#L657-L705),
[status-loop modes](../../ref/sources/libimobiledevice-xcframework/src/installation_proxy.c#L445-L529),
and [gateway stage/install](../../ref/SideStore/Dependencies/minimuxer/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L859-L967).

## 15. AFC and filesystem access

The Lockdown gateway uses the native AFC client for its file operations. It creates
AFC service clients through its `withService` helper, uses file handles and defers
file closure, and exposes directory listing, file reads and metadata. IPA transfer
uses `PublicStaging/{bundleID}.ipa`; app bundle transfer creates directories beneath
`PublicStaging` and copies enumerated files. These are device paths assumed by the
gateway, not path guarantees supplied by AFC.

AFC’s C API reports a byte count separately from its status. The gateway’s IPA path
makes one `afc_file_write` call for the entire `Data` buffer, does not chunk the
Lockdown transfer, and does not check `bytesWritten`. The app-bundle path also sends
each file in one call and casts its length to UInt32. The native `afc_file_write`
implementation has a confirmed error-path defect: when its packet dispatch returns
an error, it returns `AFC_E_SUCCESS` after setting a count from the dispatch result.
That combination means the wrapper can miss a failed or short transfer. The outcome
depends on the native failure path and was not executed.

The RSD branch does not use C AFC. It implements AFC packet framing in Swift, chunks
file writes, but converts peer-declared 64-bit lengths to allocation sizes without a
fixed maximum and ignores some mkdir/close response statuses. This custom branch is
part of the gateway/RP integration and has separate parser and resource risks.

[Gateway AFC staging and file operations](../../ref/SideStore/Dependencies/minimuxer/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L757-L924),
[app-bundle transfer](../../ref/SideStore/Dependencies/minimuxer/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L969-L1082),
[native write result handling](../../ref/sources/libimobiledevice-xcframework/src/afc.c#L942-L975),
and [RSD AFC parser](../../ref/SideStore/Dependencies/minimuxer/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L790-L826).

## 16. Misagent and profile refresh

Native Misagent’s client supports install, copy, copy-all and remove. Its Lockdown
service helper uses the native `com.apple.misagent` service name. Install sends a
plist with `MessageType=Install`, the profile data and `ProfileType=Provisioning`.
CopyAll and Remove similarly send typed requests and parse a dictionary containing
an integer Status. The gateway frees the returned profile plist and serializes it to
XML for its Lockdown dump operation.

The gateway’s normal profile path manually asks Lockdown to start its
`DeviceService.misagent` raw service string, then constructs a native Misagent
client from that descriptor. That string is
`com.apple.mobile.MCInstall.shim.remote` in this pinned Minimuxer source, while the
native `misagent_client_start_service` helper uses `com.apple.misagent`. This
difference is source-confirmed; whether the device accepts the shim with the typed
client is runtime-unverified and must not be silently “corrected” based on the C
helper alone.

For the RP branch, the gateway sends Misagent request plists on an RSD service
stream. It is separate from native libimobiledevice Misagent calls.

SideStore’s normal `refresh` pipeline obtains renewed profiles and installs them
one by one through Minimuxer. Its `RefreshAppOperation` contains no IPA upload,
installation_proxy Install, signing or code-signature rewrite. A profile-only refresh
can update provisioning data when the signing identity and installed signature are
otherwise acceptable. It does not repair a revoked/invalid signing certificate,
re-sign the executable, fix a damaged signature, or guarantee application launch.
Full install/re-sign is a different pipeline.

[Misagent wire operations](../../ref/sources/libimobiledevice-xcframework/src/misagent.c#L65-L168)
and [copy/remove](../../ref/sources/libimobiledevice-xcframework/src/misagent.c#L171-L285),
[service names](../../ref/SideStore/Dependencies/minimuxer/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L56-L77)
and [profile gateway methods](../../ref/SideStore/Dependencies/minimuxer/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L632-L730),
[SideStore profile-only refresh](../../ref/SideStore/SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift#L13-L68)
and [refresh pipeline definition](../../ref/SideStore/SideStore/Core/Operations/OperationStepDefinition.swift#L258-L279).

## 17. Minimuxer integration and C/Swift call-site inventory

The SwiftPM target imports the binary module `libimobiledevice`. Its direct dependency
graph also imports DeviceGatewayAPI, MinimuxerCommon and RemotePairingKit’s
OpenSSL/RPPairing products. The main Minimuxer package depends on both
`IdeviceGateway` and `LibimobiledeviceGateway`; they are alternatives selected via
`GatewayBackend`, not layers that call into one another. IDevice is a separate binary
target.

| Swift call site / operation | Direct native calls                                                                                         | Arguments and result                                      | Ownership and cleanup                                                  | Execution/error boundary                                                      |
|-----------------------------|-------------------------------------------------------------------------------------------------------------|-----------------------------------------------------------|------------------------------------------------------------------------|-------------------------------------------------------------------------------|
| `syncStart` / debug setting | `idevice_set_debug_level`; plist parsing is Foundation; RP identity goes to `rppairing_identity_from_plist` | Toggles global native logging; parses raw pairing content | Pairing bytes retained on gateway; RP identity value stored on gateway | `start` dispatches sync method; parser and native error become gateway errors |
| `withDevice`                | `idevice_new_with_options` with cached UDID and USBMUX+NETWORK bits; `idevice_free`                         | Returns opaque `idevice_t` or native code                 | Defer frees device                                                     | Connection failure maps to gateway connectionFailed                           |
| `withLockdown`              | `lockdownd_client_new_with_handshake`; `lockdownd_client_free`                                              | Device handle, optional label                             | Defer frees; native free attempts StopSession                          | Handshake failure maps to broad connectionFailed plus code                    |
| `syncGetLockdownValue`      | `lockdownd_get_value`, `plist_get_string_val`, `plist_free`, `free`                                         | Key string to a plist node and allocated C string         | Frees plist and string                                                 | Native errors mapped to serviceError                                          |
| `withService`               | `lockdownd_start_service`; typed `*_client_new` and `*_client_free`; descriptor_free                        | Service identifier, descriptor and typed client           | Defer cleanup in reverse order                                         | Start failures become serviceError; typed constructor code retained in reason |
| Install/uninstall           | `instproxy_install`, `instproxy_uninstall`                                                                  | Package path or bundle identifier; nil callbacks          | Local options plist freed; per-operation clients closed                | Blocking native operation dispatched to global concurrent queue               |
| Profile management          | `misagent_install/copy_all/remove`                                                                          | Profile bytes, profile ID, returned plist                 | Input plist and returned profile plist freed                           | Native code translated to generic serviceError                                |
| AFC and app bundle          | AFC client, make-dir, open/read/write/close, metadata/directory functions                                   | Device paths, C buffer and lengths                        | File/client/dictionary buffers freed with matching routines            | Single-call writes; byte counts not checked                                   |
| House Arrest                | `house_arrest_send_command`, `house_arrest_get_result`                                                      | VendContainer and bundle ID                               | Result plist freed                                                     | Generic service errors                                                        |
| Image mounter               | `mobile_image_mounter_lookup_image/mount_image/mount_image_with_options`                                    | Image, signature/trustcache/manifest, options             | Data borrowed for call; client freed                                   | Generic service errors                                                        |
| Heartbeat                   | `heartbeat_send`, `heartbeat_receive_with_timeout`                                                          | Interval and reply timeout                                | Client freed per service operation                                     | Native timeout/error mapped by wrapper                                        |
| Debugserver                 | `debugserver_command_new/free`, `debugserver_client_send_command`                                           | Command plus duplicated argument strings                  | Command/response/duplicated strings freed                              | Native status mapped to generic service error; logs arguments                 |
| RP route                    | `rppairing_client_*`, tunnel, RSD and stream calls                                                          | RP identity, endpoint, service ports and raw buffers      | Separate RPK cleanup functions                                         | Not a libimobiledevice C call; same Swift dispatcher wrapper                  |

The gateway keeps service operations scoped in nested helpers. Client handles and
plists have explicit defers in ordinary paths. The notable exceptions and failure
paths are described in ``15, 22–26; this table should not be read as proof every C
implementation allocation is safe.

[Swift gateway implementation](../../ref/SideStore/Dependencies/minimuxer/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L321-L373)
and [SwiftPM target boundaries](../../ref/SideStore/Dependencies/minimuxer/DeviceGateway/Package.swift#L60-L104).

## 18. Remote Pairing and RSD integration

libimobiledevice itself does not implement the Remote Pairing identity protocol,
pair verification, encrypted Remote Pairing tunnel or RSD service discovery. The
gateway implements those branches through RemotePairingKit and Swift
`PropertyListSerialization`/custom AFC framing. Its native C path is bypassed when
`pairingFileType == .rppairing`.

Two source blockers remain in the current Minimuxer façade:

1. `MinimuxerImpl.restartMuxerServer` requires a `UDID` key in `pairingDataDict`.
   The accepted RP format requires `private_key`, `public_key` and `identifier`,
   not `UDID`. Starting the normal gateway with that record therefore fails at proxy
   restart before readiness.
2. Even if some caller augments the RP record with UDID and bypasses that gate,
   `syncStart` stores `rpIdentity` but does not populate `cachedUDID`. The gateway’s
   `verifyInitialized` requires both `isInitialized` and a nonnil cached UDID;
   `syncFetchUDID` calls that guard before it can query RSD. Thus the ordinary
   `fetchUDID`/RP service sequence remains source-blocked.

The presence of tunnel and RSD helpers does not show a working end-to-end RP path.
The separate `IdeviceGateway` has its own implementation and must be tested on its
own; do not infer that these C-gateway blockers apply to it. Full blocker history
and the prior audit are in [REMOTEPAIRINGKIT.md](REMOTEPAIRINGKIT.md) and
[MINIMUXER.md](MINIMUXER.md).

[RP identity and gateway initialization](../../ref/SideStore/Dependencies/minimuxer/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L134-L170)
and [Lockdown versus RP in syncStart](../../ref/SideStore/Dependencies/minimuxer/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L375-L421),
[proxy restart requirements](../../ref/SideStore/Dependencies/minimuxer/Sources/MinimuxerImpl.swift#L264-L315).

## 19. IDevice comparison

The matrix compares the pinned source and its existing audit, not programming
languages as a proxy for quality. `IDevice` is a separate Rust-backed XCFramework
and Minimuxer gateway. It is the default backend in the pinned Minimuxer API and
SideStore wrapper. Classifications describe what source contains and consumes; they
do not certify device behavior.

| Capability              | libimobiledevice C gateway                                                                                    | IDevice Rust gateway                                                                   | Evidence class                                                                        |
|-------------------------|---------------------------------------------------------------------------------------------------------------|----------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------|
| Device discovery        | Implemented; proxy advertises a network device; C lookup consumes UDID                                        | Implemented through its own transport/provider and gateway                             | Both source-confirmed; on-device route unverified                                     |
| USB transport           | Native API supports USB; app gateway requests USBMUX lookup but supplies the local proxy in app context       | Not a physical USB cable path from the iOS app                                         | Partial / environment-dependent                                                       |
| Network transport       | Implemented; network records become direct TCP sockets                                                        | Implemented with its own direct TCP/adapter paths                                      | Both source-confirmed                                                                 |
| Remote Pairing identity | Separate RPK branch; current C-gateway startup is source-blocked                                              | RP is separately implemented in Rust gateway/library                                   | C path blocked; IDevice runtime unverified                                            |
| Lockdown                | Native QueryType, pair-record, StartSession, StartService, StopSession-on-free                                | Rust Lockdown implementation and explicit service handshake                            | Both implemented; semantics differ                                                    |
| TLS                     | OpenSSL selected in this XCFramework source; peer verification disabled in the OpenSSL path                   | Feature-selected Rustls/OpenSSL behavior with permissive trust settings documented     | Both need identity and network-threat review                                          |
| Pair records            | XML/binary plist bytes read from usbmuxd; native pairing/save APIs exist; fake proxy reads but cannot save    | Rust record structures/FFI; separate serialization and state                           | Not interchangeable without explicit conversion                                       |
| RSD                     | Not in libimobiledevice; gateway delegates to RPK                                                             | Implemented through IDevice’s RP/RSD stack                                             | Separate protocol implementations                                                     |
| Service startup         | Lockdown service descriptor, then direct socket and typed C client                                            | StartService plus a new typed service connection                                       | Both source-confirmed; service TLS failure handling differs                           |
| AFC                     | Native typed C library; used for staging, reads and metadata                                                  | Rust AFC implementation; used for transfer and reads                                   | Both implemented                                                                      |
| Installation proxy      | Native API supports browse/lookup/install/upgrade/uninstall; gateway consumes install/uninstall only          | Rust installation_proxy service implementation                                         | Both implemented, call coverage differs                                               |
| Misagent                | Native install/remove/copy-all; gateway consumes all three                                                    | Rust Misagent implementation used for normal refresh                                   | Both implemented; device acceptance unverified                                        |
| Application enumeration | Native Browse APIs exist but gateway does not consume them                                                    | Available through Rust service methods and gateway                                     | Native implemented-unused; IDevice implemented                                        |
| Profile management      | Native Misagent API and wrapper calls                                                                         | Rust Misagent API and gateway                                                          | Both source-confirmed                                                                 |
| Error handling          | Native enums converted into coarse gateway error categories and numeric reason text                           | Rust errors retain structured source/I/O context more often; Minimuxer can still remap | Tradeoff; compare [IDEVICE.md §18](IDEVICE.md#18-error-taxonomy-and-information-loss) |
| Memory boundary         | C opaque pointers and manual free; Swift defers common objects; library internals are C                       | Rust ownership inside library but C ABI/Swift wrappers still need validation           | Different risk surfaces; neither “automatically safe”                                 |
| Concurrency             | Swift gateway is unchecked Sendable and uses concurrent global FFI queue; libusbmuxd has global mutable state | Rust async/runtime path with its own state/FFI rules                                   | Both need lifecycle stress validation                                                 |
| Swift integration       | C module and binary XCFramework, plus RemotePairingKit products                                               | C ABI XCFramework and gateway wrapper                                                  | Both require packaging and ABI verification                                           |
| Build complexity        | C/autoconf, four merged native archives, OpenSSL and binary packaging                                         | Rust/cargo plus XCFramework generation and its native/TLS feature set                  | Different toolchains and artifact chains                                              |
| iOS compatibility       | Recipe declares iOS device/simulator slices; no released binary inspected                                     | IDevice package declares iOS support; runtime matrix remains open                      | Unverified on physical iOS for this use                                               |

The C path is not categorically superior or inferior. It offers a mature typed C
surface and explicit native Lockdown operations, but has a multi-library build,
manual FFI ownership, a peer-verification concern and a proxy dependency in this
app integration. IDevice has a different Rust and RP/RSD implementation with its
own TLS, error and ABI tradeoffs. The first choice should be the backend whose exact
required service and trust behavior passes device validation with a maintainable
single source of truth.

[Minimuxer backend selection/default](../../ref/SideStore/Dependencies/minimuxer/Sources/MinimuxerApi.swift#L173-L248),
[IDevice audit](IDEVICE.md),
and [binary package target declarations](../../ref/SideStore/Dependencies/minimuxer/DeviceGateway/Package.swift#L40-L104).

## 20. SideStore versus AltSideStore

Both pinned application repositories point their Minimuxer dependency at the exact
same gitlink commit `12be70dc2627307a16bfd2dc7a009080d5bec909`. The libimobiledevice
gateway and its package manifest therefore come from the same source revision in
both pinned apps. Within the gateway integration, AltSideStore does not fork the
native implementation.

The inspected app-level `MinimuxerWrapper.swift` differs in two relevant places:
AltSideStore first calls `AppBootManager.shared.ensurePairingLoaded()` before the
readiness check, and it replaces a cached-UDID value log with a redacted diagnostic.
Its persisted backend selection still defaults to `.idevice`. These changes affect
pairing readiness/logging, not native C API calls or the gateway’s remote-pairing
mechanics. This comparison is limited to the gateway package and wrapper surfaces,
not every application file.

[Submodule gitlinks](../../ref/SideStore/Dependencies/minimuxer/DeviceGateway/Package.swift)
and local pinned comparison:
[SideStore wrapper](../../ref/SideStore/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L14-L45),
[AltSideStore wrapper](../../ref/AltSideStore/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L15-L46).

## 21. Historical BrokenPipe investigation

The supplied historical message was produced by the IDevice Lockdown path. Its cause
remains unverified. It is not evidence of a libimobiledevice failure.

The C route is meaningfully different at several boundaries: the local metadata
proxy returns the pair record and BUID; native Lockdown does QueryType, reads its
pair record via libusbmuxd, performs the native HostID/legacy-pair checks, starts a
session and optionally upgrades TLS; a C Lockdown client free attempts StopSession.
The IDevice audit documents its own TCP, handshake, TLS, errors and teardown
sequence. Both eventually rely on a reachable device endpoint and device service
acceptance; the C network-device branch connects directly to the advertised
sockaddr.

These differences can help isolate the failure phase, but they do not show that C
will fix it. Compare one variable at a time and retain redacted phase data:

1. Confirm endpoint IP/port reachability and route immediately before the attempt.
2. Confirm the imported record format and match the UDID used for the TCP target.
3. Record whether TCP connect succeeds, then whether QueryType responds.
4. Record ReadPairRecord result, HostID presence, and any ValidatePair result without
   logging credential values.
5. Record StartSession request outcome, response status and whether
   EnableSessionSSL/SessionID were present.
6. Record the first TLS read/write result and native error code separately from the
   prior Lockdown response.
7. Record StartService identifier, returned port/TLS flag, connect result, first
   service request and who closed the stream first.
8. Repeat only with one controlled variable changed: backend, route, record source,
   or service. Do not unpair/reset pairing data as a diagnostic default.

If this is rerun on libimobiledevice, do not label the result as a replay of the
historical IDevice error. Preserve that original attribution and keep its root cause
open.

[IDevice BrokenPipe trace](IDEVICE.md#19-brokenpipe-end-to-end-investigation-and-decision-tree),
[Minimuxer diagnostic tree](MINIMUXER.md#19-brokenpipe-diagnostic-investigation),
and [native connection/handshake sources](../../ref/sources/libimobiledevice-xcframework/src/idevice.c#L519-L598)
and [Lockdown handshake](../../ref/sources/libimobiledevice-xcframework/src/lockdown.c#L699-L790).

## 22. FFI ownership and memory safety

The normal gateway’s C object lifetime pattern is mostly explicit:

| Native object or buffer                  | Ownership rule in consumed path                                               | Swift cleanup observed                                                                     |
|------------------------------------------|-------------------------------------------------------------------------------|--------------------------------------------------------------------------------------------|
| `idevice_t`                              | Returned handle owned by caller                                               | `idevice_free` in defer                                                                    |
| `lockdownd_client_t`                     | Client owns its plist service/socket state                                    | `lockdownd_client_free` in defer; may StopSession                                          |
| Service descriptor                       | Allocated output from StartService                                            | `lockdownd_service_descriptor_free` in defer                                               |
| Typed AFC/instproxy/Misagent/etc. client | Client wraps service transport                                                | Matching `*_client_free` in defer                                                          |
| `plist_t` request/result                 | Tree ownership; insertion transfers children; returned result owned by caller | `plist_free` for root/result                                                               |
| Allocated C string                       | Returned buffer owned by caller                                               | `free` after Swift string copy                                                             |
| AFC dictionary / debugserver response    | C allocated buffers                                                           | `afc_dictionary_free` / `free`                                                             |
| Input Swift `Data` bytes                 | Borrowed pointer valid for synchronous FFI call                               | Swift buffer scope encloses call                                                           |
| Debugserver command args                 | Gateway duplicates each string with `strdup`                                  | Frees duplicated args and command; exact native copy semantics should remain in ABI review |
| RSD receive buffer                       | RemotePairingKit-owned output buffer                                          | `free` in `rsdRecvPlist`                                                                   |

This is not proof of whole-library memory safety. Native code has allocation paths
that do not uniformly check allocation results. The property-list service allocates
peer-declared lengths. The C AFC write error path can compute an incorrect count and
return success. The custom RSD AFC parser allocates from peer-declared sizes. Those
are confirmed source conditions; exploitability and concrete crash behavior were
not tested.

The public API uses opaque pointers and C enums bridged into Swift. Keep every
native handle scoped, copy data before releasing native buffers, use the matching
destroy function, and do not retain borrowed pointers across an async suspension.
No native callback is supplied for the gateway’s installation operations, so the
status callback lifetime is not exercised by this wrapper.

[Gateway ownership examples](../../ref/SideStore/Dependencies/minimuxer/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L321-L373)
and [debugserver buffers](../../ref/SideStore/Dependencies/minimuxer/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L1162-L1194),
[plist C ownership](../../ref/sources/libimobiledevice-xcframework/src/property_list_service.c#L109-L152)
and [native AFC write path](../../ref/sources/libimobiledevice-xcframework/src/afc.c#L942-L975).

## 23. Concurrency, blocking calls and cancellation

The gateway is a global shared instance and is declared `@unchecked Sendable`.
It stores mutable initialization, pairing, UDID, RP identity, tunnel and RSD state.
Its async public methods call `withFFIDispatch` with the default
`DispatchQueue.global()`. That is a concurrent global queue: it offloads blocking
native calls from the Swift task but does not serialize them. Minimuxer’s actor
serializes its own status/mount state, not all direct gateway state accesses.

Some C clients have per-client locks (AFC and installation proxy), but each gateway
call often creates a separate client, and the libusbmuxd module has shared mutable
protocol-version/tag/listing globals. No source evidence establishes a single
gateway-wide lock around overlapping operations. The current architecture therefore
has a race/lifecycle validation requirement across start, stop, reconnect, endpoint
change and concurrent service operations.

`withFFIDispatch` does not install a task-cancellation handler or cancel the queued
synchronous closure. A Lockdown handshake, AFC transfer or nil-callback
installation_proxy command can continue after the awaiting Swift task is cancelled.
These operations can block the background queue; the async signature alone does not
make them nonblocking or interruptible. Standard Lockdown/AFC calls in this gateway
do not pass explicit per-operation timeouts. The RP plist streams use RPK timeout
arguments, but the RP path has its own state and parser.

[Unchecked shared gateway state](../../ref/SideStore/Dependencies/minimuxer/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L70-L138),
[global concurrent dispatcher](../../ref/SideStore/Dependencies/minimuxer/Common/FFIDispatcher.swift#L11-L29),
[Minimuxer state actor and gateway access](../../ref/SideStore/Dependencies/minimuxer/Sources/MinimuxerImpl.swift#L71-L83),
and [libusbmuxd globals](../../ref/sources/libimobiledevice-xcframework/Dependencies/libusbmuxd/src/libusbmuxd.c#L130-L132).

## 24. Error taxonomy and information loss

| Failure                         | Native/Swift path                                                   | What reaches caller                                    | Limitation                                                                          |
|---------------------------------|---------------------------------------------------------------------|--------------------------------------------------------|-------------------------------------------------------------------------------------|
| No device / invalid UDID        | usbmux lookup; `idevice_new_with_options`                           | `connectionFailed` plus numeric code                   | Several lookup/socket cases become generic NO_DEVICE/unknown                        |
| Missing pair record             | `userpref_read_pair_record` via ReadPairRecord                      | Native Lockdown enum, then connection/service category | Proxy may return READ_ERROR or no record; Swift does not expose full userpref error |
| Invalid record / missing HostID | C plist parse and Lockdown handshake; Minimuxer key-presence parser | Invalid-pairing or connection failure                  | Presence/type/crypto validation are separate checks                                 |
| Pairing rejected                | Pair/ValidatePair result and Lockdown error                         | Numeric Lockdown code through wrapper                  | Device reason may be flattened                                                      |
| Lockdown session failure        | QueryType, record, StartSession or session TLS                      | ConnectionFailed with native code                      | No phase-rich structured error object                                               |
| TLS failure                     | Native TLS code; service SSL may be ignored by constructor          | Native error or later protocol error                   | Can be misattributed as service I/O failure                                         |
| Service unavailable             | StartService error or typed-client construction                     | ServiceError plus code                                 | Distinct device “unknown service” versus socket/TLS failure may collapse            |
| Reset / BrokenPipe              | Socket error in C read/write                                        | Often generic native connection/service error          | C mapping may discard OS errno; IDevice exposes a different Rust socket error       |
| Timeout                         | Lockdown/property-service or RP timeout                             | Error enum/category                                    | Native wrapper does not preserve a detailed timeout phase                           |
| Partial AFC transfer            | AFC return + byte count                                             | Gateway checks status but ignores count                | Native write error path can report success; short count not caught                  |
| Installation failure            | installation_proxy terminal error/status                            | Native status code to generic serviceError             | Gateway supplies no progress callback                                               |
| Misagent failure                | Plist/transport/status result                                       | Numeric Misagent code in reason                        | C collapses lower property-service errors                                           |
| Invalid plist                   | libplist parser result                                              | Plist error then caller-specific broad category        | Declared frame size may be allocated before parsing                                 |
| Allocation failure              | Native allocation/result paths                                      | Varies by function; sometimes generic/no-memory        | Not consistently mapped                                                             |
| Cancellation                    | Swift task cancelled during dispatched sync call                    | No guaranteed native cancellation error                | Closure may finish after caller stops awaiting                                      |
| Cleanup failure                 | Native free/close return values                                     | Commonly ignored by Swift `defer`                      | Cleanup failure may be invisible                                                    |

The source supports separating transport, pairing, session TLS, service-start and
operation status in byStore’s own errors. Do not map every socket close to VPN
failure or treat a gateway category as the originating native code.

[Gateway error mapping](../../ref/SideStore/Dependencies/minimuxer/DeviceGateway/DeviceGatewayError.swift#L1-L61),
[Lockdown error conversion](../../ref/sources/libimobiledevice-xcframework/src/lockdown.c#L699-L790),
[Misagent conversion](../../ref/sources/libimobiledevice-xcframework/src/misagent.c#L39-L63),
and [Minimuxer’s error classification](MINIMUXER.md#18-error-taxonomy-and-recovery-boundaries).

## 25. Input validation and protocol parsing

| Input boundary        | Source behavior                                                                                                        | Static concern                                                                                                  |
|-----------------------|------------------------------------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------|
| usbmux frame          | libusbmuxd reads a fixed header and allocates declared payload; no uniform maximum is enforced in the inspected parser | Oversized length can create allocation pressure; header underflow/partial-read handling needs hardening         |
| Minimuxer proxy frame | Rejects less than header length or above configured max                                                                | Better bounded ingress, but network bind scope is unspecified and payload plist still needs semantic validation |
| Lockdown plist frame  | Four-byte length, allocate declared body, parse XML/binary                                                             | No service-level maximum before allocation; initial header exact-read not checked                               |
| Device identifier     | Gateway requires nonempty parsed UDID and passes it to native lookup                                                   | No strict canonical format validation at the gateway                                                            |
| Pair-record fields    | Required keys checked by presence in Swift; native code validates key types/HostID in selected paths                   | Key presence alone does not establish valid certs or a compatible trust record                                  |
| StartService port     | 64-bit plist integer assigned into uint16_t without explicit upper bound                                               | Truncation/wrap is possible for malformed peer response                                                         |
| AFC C data            | 32-bit file/write sizes, packet parser and peer response                                                               | Gateway casts whole file length and ignores bytesWritten                                                        |
| RSD AFC lengths       | 64-bit peer lengths converted to Int and used for Data/array allocation                                                | No explicit per-frame maximum; resource exhaustion possible                                                     |
| Installation status   | Plist status/error fields parsed by type                                                                               | No callback in C gateway; RSD loop waits for Complete/Error without a total operation deadline                  |
| Strings               | C strings created from Swift UTF-8 and response buffers converted via NUL termination                                  | Embedded NUL/truncation and missing semantic validation require interface-level checks                          |

The 512-level plist nesting limit protects one dimension only. Length, allocation,
integer conversion, response type and operation timeout are separate bounds and
should be designed explicitly in a byStore-owned protocol layer.

[usbmux packet parser](../../ref/sources/libimobiledevice-xcframework/Dependencies/libusbmuxd/src/libusbmuxd.c#L130-L180)
and [receive path](../../ref/sources/libimobiledevice-xcframework/Dependencies/libusbmuxd/src/libusbmuxd.c#L341-L426),
[Lockdown plist framing](../../ref/sources/libimobiledevice-xcframework/src/property_list_service.c#L183-L260),
[service port conversion](../../ref/sources/libimobiledevice-xcframework/src/lockdown.c#L1320-L1399)
and [RSD AFC lengths](../../ref/SideStore/Dependencies/minimuxer/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L790-L826).

## 26. Logging and sensitive information

The gateway toggles libimobiledevice and RPPairing debug levels from its logging
setting. Native debug calls include device UDID, HostID/session identifiers, service
names, socket addresses, plist contents and raw malformed protocol buffers in some
paths. Gateway logs include service identifiers, endpoint addresses, app IDs/paths,
debugserver arguments, RP service replies and pairing dictionary key names. The
inspected code does not intentionally log the Lockdown record’s private-key bytes,
but raw protocol logging can still expose device/account metadata and profile data.

Most native output is conditional on the library debug level; Cython/tools can also
print from their own processes and are not the iOS consumer. Debug logging should be
off in release operation by default. If enabled for support, redact UDID, HostID,
SessionID, local/remote addresses, app paths and plist payloads; never include pair
record values, certificate/private-key bytes, provisioning profiles or authentication
secrets in exported logs.

[Gateway logging toggle](../../ref/SideStore/Dependencies/minimuxer/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L128-L132),
[Lockdown diagnostics](../../ref/sources/libimobiledevice-xcframework/src/lockdown.c#L615-L654)
and [raw plist logging](../../ref/sources/libimobiledevice-xcframework/src/property_list_service.c#L228-L259).

## 27. Prioritized security findings

Severity is about source-supported risk, not a demonstrated exploit. No P0 or P1
finding is established by this static audit.

| ID / priority | Component and source                  | Confirmed behavior and preconditions                                                                                                  | Potential impact / exploitability evidence                                                                                                                             | Mitigation and validation                                                                                                                                                                                 |
|---------------|---------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| LID-01 — P2   | OpenSSL Lockdown TLS; `src/idevice.c` | Peer verification mode is disabled; a reachable peer can complete TLS without this layer verifying its certificate                    | Missing peer identity binding on the TLS connection. MITM impact depends on route, device trust and protocol; no exploit or full bypass demonstrated                   | Establish and test device identity verification if protocol supports it; otherwise require a trusted authenticated route and document limits. Capture both session/service handshake identity on a device |
| LID-02 — P2   | libusbmuxd and property-list service  | Declared frame lengths drive allocations without an application cap; partial/zero-progress framing checks are incomplete              | Malformed endpoint/proxy data can cause memory pressure or stall. No crash was executed                                                                                | Add a configurable maximum, exact header reads, overflow/zero-progress guards; fuzz malformed lengths, partial reads and timeouts                                                                         |
| LID-03 — P2   | Minimuxer listener                    | `NWListener` is created without a requested local bind endpoint while comments assert loopback; ReadPairRecord returns raw pair bytes | Interface exposure is not established from source; if reachable beyond trusted local callers, pairing material may be disclosed. No external reachability demonstrated | Bind explicitly to loopback or prove platform scope, restrict commands/peers, and test from loopback plus other interfaces                                                                                |
| LID-04 — P2   | AFC write and Swift wrapper           | Native dispatch failure path returns success; Swift sends whole buffer once and ignores bytesWritten                                  | A failed/short IPA or file upload can be mistaken for success. Confirmed code path, runtime frequency unknown                                                          | Fix native error return; chunk writes; require exact byte counts; inject socket failures and verify no install follows incomplete upload                                                                  |
| LID-05 — P2   | Gateway state and FFI dispatcher      | Shared gateway is unchecked Sendable; async FFI calls use concurrent global queue; libusbmuxd has unsynchronized globals              | Start/stop/endpoint changes and parallel operations can race. A concrete race was not reproduced                                                                       | Isolate gateway state with actor/serial executor or locks; stress overlapping start, refresh, disconnect and cleanup under sanitizers                                                                     |
| LID-06 — P3   | Service TLS error propagation         | Generic service constructor ignores `service_enable_ssl` return and reports client creation success                                   | TLS negotiation failure may be observed later as a generic service error; not proof of plaintext acceptance                                                            | Propagate TLS setup failure and test service-level TLS failure separately from session TLS                                                                                                                |
| LID-07 — P3   | Debug logging                         | Debug paths can include identifiers, addresses, plist contents and raw malformed bytes                                                | Sensitive metadata may enter diagnostic logs if verbose mode is enabled; no private-key logging found                                                                  | Keep off by default; redact and suppress raw payloads in release support logs                                                                                                                             |

No entry claims a confirmed memory corruption exploit or remote code execution.
Several entries need physical-device or controlled mock validation before severity or
mitigation effectiveness is finalized.

[OpenSSL verification](../../ref/sources/libimobiledevice-xcframework/src/idevice.c#L1120-L1123)
and [verify mode](../../ref/sources/libimobiledevice-xcframework/src/idevice.c#L1330-L1368),
[frame readers](../../ref/sources/libimobiledevice-xcframework/src/property_list_service.c#L183-L260)
and [libusbmuxd receive](../../ref/sources/libimobiledevice-xcframework/Dependencies/libusbmuxd/src/libusbmuxd.c#L341-L426),
[listener](../../ref/SideStore/Dependencies/minimuxer/Sources/Services/UsbmuxdProxyServer.swift#L48-L105)
and [AFC write](../../ref/sources/libimobiledevice-xcframework/src/afc.c#L942-L975).

## 28. Tests and test infrastructure

The native repository has no libimobiledevice device-service test suite wired into
its XCFramework workflow. Its CI job builds and packages the framework. The nested
libplist submodule contains parser tests and fixtures for XML, binary plist, malformed
values, recursion, large arrays and integer encodings, but the XCFramework recipe
configures libplist with `--without-tests`. No native tests or device operations were
run in this audit.

Minimuxer and the app have their own tests and workflows, but those do not establish
libimobiledevice’s C framing, TLS or physical-device behavior. A focused adoption
matrix should cover:

| Area            | Required cases                                                                                     | Test environment                                 |
|-----------------|----------------------------------------------------------------------------------------------------|--------------------------------------------------|
| Discovery       | Missing device, wrong UDID, network record, bad sockaddr, multiple candidates                      | Mock usbmux proxy; then physical device          |
| Pairing         | Valid Lockdown record, absent/malformed HostID, missing certs, wrong UDID, read/save record        | Fixture tests; paired iPhone                     |
| Lockdown        | QueryType rejection, version query, StartSession accepted/rejected, missing SessionID, StopSession | Protocol mock; physical iPhone                   |
| TLS             | Session SSL on/off, wrong peer, wrong host identity, handshake abort, legacy version               | TLS harness; supported iOS-version device matrix |
| Service startup | Unknown service, invalid port, SSL required, service closes after StartService                     | Mock; physical device                            |
| AFC             | Existing/missing PublicStaging, short writes, large files, disk full, failed close, path handling  | Mocked AFC plus physical device                  |
| Installation    | IPA and app bundle stage, status progress/error/complete, partial upload, install rejection        | Physical iPhone with test IPA                    |
| Misagent        | Install/copy/remove, malformed profile, permission failure, terminal status                        | Physical iPhone with valid pairing/profile       |
| Remote Pairing  | UDID gate, cachedUDID gate, pair verify, tunnel, RSD checkin, service/AFC framing                  | RP-capable device and RPK instrumentation        |
| Lifecycle       | Cancel, stop during transfer, endpoint change, reconnect, repeated cleanup                         | Stress tests and physical reconnect loop         |
| Errors/logging  | Preserve phase/native code; no secret payloads in exported logs                                    | Unit tests plus redacted device diagnostics      |

[libplist test definitions](../../ref/sources/libimobiledevice-xcframework/Dependencies/libplist/test/Makefile.am#L1-L100),
[recipe disables tests](../../ref/sources/libimobiledevice-xcframework/justfile#L128-L161)
and [CI build-only job](../../ref/sources/libimobiledevice-xcframework/.github/workflows/ci.yml#L13-L40).

## 29. byStore backend options

| Option                    | Required function and dependencies                                                                  | Main tradeoffs                                                                                                                                           | Remote Pairing and maintenance                                                                                 |
|---------------------------|-----------------------------------------------------------------------------------------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------|----------------------------------------------------------------------------------------------------------------|
| A — IDevice only          | Existing Rust backend for Lockdown, AFC, installation_proxy, Misagent and its RP/RSD implementation | Avoids a second parallel device stack; keeps Rust FFI/ABI, TLS and artifact risks; less C dependency surface                                             | RP has a distinct implementation and still requires end-to-end device proof; one backend is easier to diagnose |
| B — libimobiledevice only | Native C library + plist/glue/usbmuxd + OpenSSL packaging and a working network/proxy path          | Rich typed APIs and established C service coverage; manual C ownership, multi-slice build, TLS peer-verification question, proxy and artifact provenance | Does not implement RP itself; current C gateway delegates RP to RPK and its startup is source-blocked          |
| C — Hybrid                | Both backend artifacts with byStore routing/fallback policy                                         | Duplicated state, pairing/error semantics, TLS, package integration and device matrix; fallback can obscure partial operations                           | Adds no demonstrated required capability over one tested backend in this audit; only justified by a proven gap |

**Recommendation: Option A for the first byStore device-service implementation.**
The pinned Minimuxer package defaults to IDevice, and the existing audit contains a
broader Rust/RP implementation with service ownership and error detail. Choosing one
backend avoids hidden retry/fallback after a partial install or profile update. This
is an engineering starting point, not a runtime endorsement: IDevice’s TLS, pairing,
artifact and physical-device gates remain open. Reconsider Option B only for a
specific missing IDevice capability after the native XCFramework passes the same
device matrix. Do not build a hybrid until a reproducible feature or compatibility
gap makes the second backend worth its additional trust and state surface.

## 30. Minimal byStore-owned integration boundary

Keep the app independent of either SDK behind one narrow async interface. It should
report phase-specific errors and make cleanup explicit. Persist pairing/trust
material separately from the operation object; never return private credentials in
diagnostic results.

```swift
protocol DeviceService {
    func connect(using endpoint: DeviceEndpoint,
                 pairing: PairingMaterial) async throws -> DeviceSession
    func identify(_ session: DeviceSession) async throws -> DeviceIdentity
    func validatePairing(_ session: DeviceSession) async throws -> PairingStatus
    func startService(_ service: DeviceServiceName,
                      on session: DeviceSession) async throws -> DeviceServiceHandle
    func stageIPA(_ file: PreparedIPA,
                  on session: DeviceSession) async throws -> StagedPackage
    func install(_ package: StagedPackage,
                 on session: DeviceSession) async throws -> InstallResult
    func refreshProfiles(_ profiles: [ProvisioningProfile],
                         on session: DeviceSession) async throws -> ProfileRefreshResult
    func close(_ session: DeviceSession) async
}
```

This is a documentation-only sketch. Implementations should encode stages such as
TCP connect, pairing, Lockdown session, TLS, service startup, transfer and terminal
operation result in a typed error. Keep a profile-only refresh API distinct from
full IPA install; don’t let a generic “refresh” method silently choose between them.
IDevice and libimobiledevice may each implement different subsets; unimplemented
operations should fail explicitly rather than being simulated.

## 31. Installation, refresh and connection diagrams

### Full installation

```mermaid
flowchart LR
    A["byStore: prepared and signed IPA"] --> B["Backend: transport to device"]
    B --> C["AFC: write PublicStaging package"]
    C --> D["Installation Proxy: Install PackagePath"]
    D --> E{"Terminal status"}
    E -->|Complete| F["Operation reports service completion"]
    E -->|Error| G["Operation reports install error"]
    F --> H["Separate check: app visible and launchable"]
```

Signing and preparation happen before transfer. In the inspected C gateway, AFC
staging and installation_proxy are separate. Service completion is not the same as
SpringBoard visibility or successful launch.

### Profile-only refresh

```mermaid
flowchart LR
    A["byStore / SideSign: obtain renewed profile"] --> B["Minimuxer gateway"]
    B --> C["Lockdown StartService or RP RSD route"]
    C --> D["Misagent Install profile"]
    D --> E{"Status"}
    E -->|Success| F["byStore records profile refresh result"]
    E -->|Error| G["Report profile/service error"]
    F -. " does not upload IPA or rewrite code signature " .-> H["Existing installed app"]
```

The SideStore normal refresh operation installs profiles only. Full resign/reinstall
has a separate operation pipeline.

### Device connection

```mermaid
flowchart LR
    A["byStore endpoint selection"] --> B["Optional LocalDevVPN route"]
    B --> C["Minimuxer local usbmux metadata listener"]
    C --> D["ListDevices / ReadPairRecord / ReadBUID"]
    D --> E["libimobiledevice Network device record"]
    E --> F["Direct TCP to device Lockdown port"]
    F --> G["Lockdown session and optional TLS"]
    G --> H["Direct TCP to service port"]
    R["Separate RP backend: RemotePairingKit"] --> T["Encrypted RP tunnel"]
    T --> U["RSD service discovery and stream"]
```

The RP branch is not shown as a C usbmux stream. The fake proxy supplies metadata;
the network connection code uses the advertised device sockaddr.

## 32. Runtime validation plan before adoption

The following work is required before selecting or shipping this backend. It was not
performed in this audit.

| Priority | Check                                                                                | What it establishes                                                         | Environment/prerequisite                                   |
|---------:|--------------------------------------------------------------------------------------|-----------------------------------------------------------------------------|------------------------------------------------------------|
|        1 | XCFramework architectures, headers, module map, symbols and minimum OS load commands | Binary slice and ABI consistency with package declaration                   | Local artifact/Xcode tooling                               |
|        2 | Link the exact iOS app target with OpenSSL and all static symbols                    | Actual Swift/Xcode integration                                              | Local Xcode build; approved dependency artifact            |
|        3 | Device discovery via the intended endpoint and proxy                                 | The exact app-side lookup works                                             | Simulator/mock first, then physical iPhone and route       |
|        4 | Pair-record parse and compatibility                                                  | Correct UDID/HostID/SystemBUID/cert bytes and no format conversion loss     | Fixture then valid paired device                           |
|        5 | Lockdown TCP and QueryType/GetValue                                                  | Endpoint and protocol reachability                                          | Physical iPhone; pairing material                          |
|        6 | StartSession, TLS negotiation and teardown                                           | Real trust/session behavior and StopSession effects                         | Physical iPhone with valid pairing                         |
|        7 | Each required StartService response and service TLS                                  | Service name, port and TLS readiness                                        | Physical iPhone; include Misagent service-name case        |
|        8 | AFC stage, exact byte count and failure recovery                                     | Package transfer integrity and path assumptions                             | Physical iPhone, disk/error injection                      |
|        9 | installation_proxy install and terminal status                                       | Full install completion behavior                                            | Prepared test IPA; valid device/profile                    |
|       10 | Misagent profile refresh                                                             | Profile-only path and failure behavior                                      | Valid profile and Apple Developer credentials where needed |
|       11 | Remote Pairing/RSD gates                                                             | Whether source blockers have been fixed and the actual RP device path works | RP-capable iPhone, working RPK setup                       |
|       12 | Disconnect/reconnect and endpoint change                                             | State invalidation, stop and restart behavior                               | Physical iPhone and route toggles                          |
|       13 | Memory/resource lifecycle                                                            | Handles, buffers, repeated errors and cleanup                               | Sanitizers/instrumentation where available                 |
|       14 | Concurrency and cancellation                                                         | Stop/start overlap, cancelled transfer, concurrent service use              | Stress harness and physical reconnect loop                 |
|       15 | Error recovery and logs                                                              | Phase attribution, no unsafe retries, no sensitive diagnostic leakage       | Redacted device logs and fault injection                   |

Simulator tests can validate package/link and isolated parser/protocol behavior; they
do not prove device pairing or Apple service acceptance. Pairing/TLS/AFC/install/
Misagent/RP checks require a physical iPhone and valid pairing. Profile generation
or refresh may additionally require valid Apple Developer credentials. User-entered
credentials remain outside this audit.

## 33. Open questions and adoption gates

- Does the released libimobiledevice XCFramework exactly match the source tag,
  compiler flags, submodule commits and OpenSSL version recorded here?
- Can the XCFramework link into the current byStore iOS deployment target without
  symbol collisions or duplicate OpenSSL providers?
- What exact host/interface scope does Network.framework choose for the Minimuxer
  listener on supported iOS versions, and can the app bind it to loopback?
- Does the target device accept the gateway’s `com.apple.mobile.MCInstall.shim.remote`
  service descriptor with a typed native Misagent client?
- Does the normal Lockdown record arrive as XML or binary plist and is its exact
  UTF-8/rawData representation accepted by libusbmuxd and libplist?
- Is a usable Lockdown pairing record always available through the proxy’s
  ReadPairRecord path, and is SystemBUID stable/correct for the device?
- Does the product actually need native Browse/Lookup, USB, House Arrest, image
  mounting or debugserver, or only install, AFC and Misagent?
- Can the OpenSSL peer-identity policy be made explicit without breaking supported
  iOS versions?
- Can test hooks bound C protocol lengths and operation deadlines without broad
  downstream API changes?
- What notices/source obligations attach to each static archive, bundled helper and
  separately supplied OpenSSL artifact for byStore distribution?

Until these gates have evidence, classify libimobiledevice as **source-audited,
not runtime-qualified**.

## 34. Source evidence index

The local relative links above point into the exact pinned checkouts under `/ref`.
The following fixed-revision permalinks identify the upstream sources without
depending on the ignored local checkout.

| Evidence                                                | Pinned source                                                                                                                                                                                                                                                                                                                                                                                                                    |
|---------------------------------------------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| Core device discovery, network transport and TLS        | [libimobiledevice `idevice.c` at pinned commit](https://github.com/SideStore/libimobiledevice-xcframework/blob/0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a/src/idevice.c)                                                                                                                                                                                                                                                           |
| Lockdown handshake, pairing, session and service start  | [libimobiledevice `lockdown.c`](https://github.com/SideStore/libimobiledevice-xcframework/blob/0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a/src/lockdown.c)                                                                                                                                                                                                                                                                          |
| Generic service and plist framing                       | [`service.c`](https://github.com/SideStore/libimobiledevice-xcframework/blob/0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a/src/service.c), [`property_list_service.c`](https://github.com/SideStore/libimobiledevice-xcframework/blob/0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a/src/property_list_service.c)                                                                                                                           |
| Install, AFC and Misagent                               | [`installation_proxy.c`](https://github.com/SideStore/libimobiledevice-xcframework/blob/0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a/src/installation_proxy.c), [`afc.c`](https://github.com/SideStore/libimobiledevice-xcframework/blob/0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a/src/afc.c), [`misagent.c`](https://github.com/SideStore/libimobiledevice-xcframework/blob/0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a/src/misagent.c) |
| Pair-record storage/read                                | [libimobiledevice `userpref.c`](https://github.com/SideStore/libimobiledevice-xcframework/blob/0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a/common/userpref.c)                                                                                                                                                                                                                                                                       |
| libusbmuxd protocol                                     | [libusbmuxd at pinned submodule commit](https://github.com/libimobiledevice/libusbmuxd/blob/93eb168bf6b07472d17781328c21df0c60300524/src/libusbmuxd.c)                                                                                                                                                                                                                                                                           |
| plist parser                                            | [libplist at pinned submodule commit](https://github.com/libimobiledevice/libplist/blob/32428abacb909988e8e960a8845a6430b17b6a60/src/plist.c), [binary plist](https://github.com/libimobiledevice/libplist/blob/32428abacb909988e8e960a8845a6430b17b6a60/src/bplist.c), [XML plist](https://github.com/libimobiledevice/libplist/blob/32428abacb909988e8e960a8845a6430b17b6a60/src/xplist.c)                                     |
| Minimuxer gateway/proxy                                 | [Pinned Minimuxer gateway](https://github.com/SideStore/minimuxer/tree/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway), [proxy server](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/UsbmuxdProxyServer.swift), [FFI dispatcher](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/FFIDispatcher.swift)                |
| SideStore refresh/install                               | [pinned SideStore refresh operation](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift), [pipeline definition](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/OperationStepDefinition.swift)                                                           |
| IDevice, RemotePairingKit, AltSideStore and LocalDevVPN | Local pinned source index: `../../ref/sources/idevice`, `../../ref/sources/RemotePairingKit`, `../../ref/AltSideStore` and `../../ref/external-apps/LocalDevVPN`. Cross-audits: [IDEVICE.md](IDEVICE.md), [REMOTEPAIRINGKIT.md](REMOTEPAIRINGKIT.md), [MINIMUXER.md](MINIMUXER.md), [SIDESTORE.md](SIDESTORE.md).                                                                                                                |

## 35. Final conclusions

- **Audit completeness:** static source, packaging, dependency and primary Swift
  integration audit completed against the recorded revisions. No runtime or artifact
  verification was performed.
- **Source-confirmed capability:** the C library implements device lookup, Lockdown,
  TLS setup, AFC, installation_proxy, Misagent and other typed services; the gateway
  consumes only a subset.
- **Remote Pairing:** supplied by RemotePairingKit/RSD code, not libimobiledevice;
  the current C gateway path is blocked by UDID/cachedUDID source gates.
- **Historical BrokenPipe:** remains attributed to the prior IDevice Lockdown path;
  root cause unknown; libimobiledevice offers a different diagnostic path, not a
  proven fix.
- **Security and reliability:** peer verification is disabled in the selected
  OpenSSL path; protocol frame bounds, listener scope, AFC byte-count handling and
  shared-state concurrency need explicit remediation/validation.
- **Adoption:** use a single backend behind a byStore-owned interface; start with
  IDevice for the minimal baseline and keep libimobiledevice out of production
  routing until its exact artifact, device and trust behavior passes the
  [runtime validation plan](#32-runtime-validation-plan-before-adoption).
- **Runtime readiness:** not established. This document is a source audit, not a
  release certification.

## 36. Repository integrity checks

Before editing, the worktree was on `dev`, clean apart from its existing
`origin/dev [ahead 1]` relation; no staged or unstaged application changes were
present. All required source references were at the exact revisions listed in
[§2](#2-scope-revisions-and-evidence-language), and their worktrees were clean.
`ref/` remained ignored by `.gitignore`. No command wrote into `/ref`, and no
build, test, network, dependency-resolution or device operation was run.

After the documentation edits, the only tracked changes are `docs/REF.md` and
cross-references in `MINIMUXER.md`, `IDEVICE.md`, `REMOTEPAIRINGKIT.md` and
`SIDESTORE.md`; this new audit is untracked. The pre-existing branch and commit
state remain unchanged.
Reference HEADs and cleanliness, `/ref/` ignore status, local source links, source
anchors, numbered headings and Mermaid fence balance were checked. No whitespace
errors were reported. Nothing was staged, committed or pushed.
