# EMProxy technical, security, and integration audit

**Audit date:** 2026-11-06  
**Scope:** Static review of the pinned EMProxy source and its pinned Minimuxer, SideStore, and AltSideStore
integrations.  
**Decision:** Do not include EMProxy in byStore’s default LocalDevVPN path. Treat it as a possible, separately gated
WireGuard compatibility adapter only after runtime and artifact validation.

## 1. Executive summary

**CONFIRMED:** At the audited revision, EMProxy is a single Rust library that binds a configured IPv4 UDP socket, uses
BoringTun as a WireGuard userspace peer, sends WireGuard handshake responses to the UDP sender, and reflects decrypted
IPv4 packets by swapping the source and destination address bytes before re-encapsulating them. IPv6 packets are logged
and discarded. The code does not create a VPN interface, install routes, terminate TCP, open a TCP service connection,
or connect to Lockdown/RSD. The repository describes it as a TCP packet proxy; the implementation does not contain TCP
stream
proxying. [README and Rust loop](../../ref/sources/em_proxy/README.md#L7-L16) · [native implementation](../../ref/sources/em_proxy/src/lib.rs#L102-L189)

**CONFIRMED:** Minimuxer packages EMProxy as a binary dependency and constructs its Swift wrapper unconditionally, but
the app feature is optional and defaults to false. SideStore starts it only when the WireGuard setting is enabled (or
from explicit diagnostics/background paths). A successful native start proves the UDP bind and worker-thread creation
returned; it does not prove a VPN route, pairing, Lockdown, or device service is
ready. [Minimuxer package](../../ref/SideStore/Dependencies/minimuxer/Package.swift#L25-L47) · [app default and boot gate](../../ref/SideStore/AltStore/Core/Extensions/UserDefaults+AltStore.swift#L121-L123) · [boot call](../../ref/SideStore/SideStore/AppBootManager.swift#L33-L52) · [native start](../../ref/sources/em_proxy/src/lib.rs#L111-L120)

**CONFIRMED:** Minimuxer’s Swift FFI wrapper consumes exactly three native symbols: <code>
set_log_callback</code>, <code>start_emotional_damage</code>, and <code>stop_emotional_damage</code>. The public C
header also declares <code>test_emotional_damage</code>, but no Rust implementation/export exists at this commit. No
pinned Swift caller uses that
declaration. [Swift wrapper](../../ref/SideStore/Dependencies/minimuxer/Sources/EMProxyImpl.swift#L57-L137) · [header](../../ref/sources/em_proxy/include/EMProxy/em_proxy.h#L9-L48) · [native exports](../../ref/sources/em_proxy/src/lib.rs#L28-L29)

**INFERRED:** EMProxy is not required for byStore’s selected external LocalDevVPN route. Excluding it from the first
implementation removes a static native binary, a second transport state machine, shared WireGuard key material, and an
optional listener surface without removing LocalDevVPN’s VPN provider or the selected device gateway. The source
supports considering EMProxy only as a later optional compatibility adapter; it does not establish that a particular
third-party WireGuard client successfully provides byStore device-service connectivity.

**UNVERIFIED:** The source archive and SwiftPM checksum are recorded, but the released XCFramework was not downloaded or
inspected. The pinned source therefore cannot be matched to the binary slices, symbols, deployment metadata, or embedded
key material. No builds, tests, network access, or runtime checks were performed for this audit.

## 2. Scope, methodology, and evidence classification

This is a read-only source audit. It inspected the tracked EMProxy tree at commit <code>
6e117e140ca7cff4ff106bdefa18147552a0e592</code>, tag <code>v0.9.3</code>, plus the named pinned Minimuxer and
application trees. The source and integration claims below use line-linked references to those checkouts. The reference
worktrees were clean at inspection.

Evidence labels mean:

- **CONFIRMED** — directly visible in the pinned source, manifest, or supporting audit.
- **INFERRED** — architectural conclusion from confirmed source behavior; not a runtime result.
- **NOT FOUND** — a bounded search of the pinned tree found no implementation or call site.
- **UNVERIFIED** — requires unavailable artifact, dependency source, or runtime evidence.
- **PROPOSED** — byStore design recommendation, not current implementation.

No source under <code>ref/</code> was modified. No dependency was downloaded, no build or test was run, and no device,
Apple service, VPN, or network endpoint was accessed. BoringTun’s package source is not vendored in the EMProxy
checkout; its internal parser and crypto implementation were not independently audited here. The documented conclusions
about those operations are limited to EMProxy’s calls into its locked BoringTun API.

## 3. Repository identity and pinned revisions

| Component                | Audited revision                                                                                          | Evidence                                                                                                     |
|--------------------------|-----------------------------------------------------------------------------------------------------------|--------------------------------------------------------------------------------------------------------------|
| EMProxy                  | SideStore/em_proxy, commit <code>6e117e140ca7cff4ff106bdefa18147552a0e592</code>, tag <code>v0.9.3</code> | <code>git describe --tags --exact-match</code> returned <code>v0.9.3</code>; HEAD equals the required commit |
| Minimuxer                | commit <code>12be70dc2627307a16bfd2dc7a009080d5bec909</code>                                              | Required pinned submodule                                                                                    |
| SideStore                | commit <code>cd260851ae99bf1fc946b123db24e89c8cd21dc6</code>                                              | Required pinned application                                                                                  |
| AltSideStore             | commit <code>b71105e804ee3184ed840be27d7664a327cb989e</code>                                              | Required comparison application                                                                              |
| AltSideStore’s Minimuxer | commit <code>12be70dc2627307a16bfd2dc7a009080d5bec909</code>                                              | Matches SideStore’s audited Minimuxer pin                                                                    |

The EMProxy tree has one Rust package, no Cargo workspace, and one Rust source module. The full tracked inventory is
listed in §4. The tag and commit establish which source was inspected; they do not establish which source produced the
published
archive. [Cargo manifest](../../ref/sources/em_proxy/Cargo.toml#L1-L24) · [release/build workflow](../../ref/sources/em_proxy/.github/workflows/ci.yml#L10-L56)

## 4. Source inventory

The pinned repository has 17 tracked files:

| File                                                                                                                                                                                | Role                                                                                                             |
|-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------|
| <code>src/lib.rs</code>                                                                                                                                                             | All Rust implementation: logging callback, process-global state, WireGuard Tunn setup, UDP loop, three C exports |
| <code>include/EMProxy/em_proxy.h</code>                                                                                                                                             | C ABI declarations and comments                                                                                  |
| <code>include/EMProxy/module.modulemap</code>                                                                                                                                       | Clang module map for the public header                                                                           |
| <code>include/em_proxy.modulemap</code>                                                                                                                                             | Second module map with the same module/header/export declaration                                                 |
| <code>Cargo.toml</code>, <code>Cargo.lock</code>                                                                                                                                    | Single-package manifest and 146 locked packages                                                                  |
| <code>tests/test_proxy.rs</code>                                                                                                                                                    | One network-dependent Rust integration-style test                                                                |
| <code>justfile</code>                                                                                                                                                               | Apple static-library and XCFramework build recipes                                                               |
| <code>.github/workflows/ci.yml</code>                                                                                                                                               | macOS build, artifact packaging, and tag-release workflow                                                        |
| <code>README.md</code>, <code>LICENSE</code>                                                                                                                                        | Project description/build notes and AGPL-3.0 license text                                                        |
| <code>.gitignore</code>                                                                                                                                                             | Build/output exclusions                                                                                          |
| <code>keys/client_privatekey</code>, <code>keys/client_publickey</code>, <code>keys/server_privatekey</code>, <code>keys/server_publickey_client</code>, <code>keys/emp.conf</code> | Fixed WireGuard-related key/config files tracked by the repository                                               |

**CONFIRMED:** There is no <code>build.rs</code>, no additional Rust source module, no feature declaration, no separate
release manifest, and no license NOTICE file in the tracked tree. The <code>cbindgen</code> build dependency is
declared, but the checkout has no build script invoking it; the checked-in header is the header available to the
XCFramework
recipe. [manifest](../../ref/sources/em_proxy/Cargo.toml#L1-L24) · [tracked workflow and build recipe](../../ref/sources/em_proxy/.github/workflows/ci.yml#L10-L56) · [header](../../ref/sources/em_proxy/include/EMProxy/em_proxy.h#L1-L48)

For the iOS static library, the recipe needs the crate source, manifest/lock, embedded key files, Apple Rust target, and
Xcode tooling. The C header/module maps are packaged as XCFramework headers. The Rust test, test-only <code>rand</code>,
CI workflow, README, and license text are not runtime modules. Whether an unused declared dependency is present in the
final archive is not established without building or inspecting it.

## 5. Cargo workspace and dependency architecture

**CONFIRMED:** <code>Cargo.toml</code> defines package <code>em_proxy 0.1.0</code>, edition 2021, crate types <code>
staticlib</code> and <code>rlib</code>, with no feature flags or workspace members. The repository release tag is <code>
v0.9.3</code>; this is distinct from the crate’s manifest
version. [manifest](../../ref/sources/em_proxy/Cargo.toml#L1-L24)

| Manifest group | Declared dependency | Locked version | Source-visible role                                                      |
|----------------|---------------------|---------------:|--------------------------------------------------------------------------|
| Runtime        | boringtun           |          0.7.1 | WireGuard Tunn creation, UDP decapsulation/encapsulation                 |
| Runtime        | base64              |         0.22.1 | Decode fixed key strings                                                 |
| Runtime        | once_cell           |         1.21.3 | Lazy process-global mutex state                                          |
| Runtime        | log                 |         0.4.29 | Error macro fallback                                                     |
| Runtime        | libc                |        0.2.189 | Declared; no use found in <code>src/lib.rs</code>                        |
| Runtime        | simple_logger       |          2.3.0 | Declared; no use found in <code>src/lib.rs</code>                        |
| Build          | cbindgen            |         0.20.0 | Declared; no <code>build.rs</code> or invocation found in tracked source |
| Development    | rand                |         0.10.0 | Random test payload generation in <code>tests/test_proxy.rs</code>       |

The BoringTun package’s direct locked graph includes <code>aead 0.5.2</code>, <code>blake2 0.10.6</code>, <code>
chacha20poly1305 0.10.1</code>, <code>hex 0.4.3</code>, <code>hmac 0.12.1</code>, <code>ip_network 0.4.1</code>, <code>
ip_network_table 0.2.0</code>, <code>nix 0.31.3</code>, <code>parking_lot 0.12.5</code>, <code>portable-atomic
1.15.0</code>, <code>rand_core 0.6.4</code>, <code>ring 0.17.14</code>, <code>tracing 0.1.44</code>, <code>untrusted
0.9.0</code>, and <code>x25519-dalek 2.0.1</code>; the latter resolves <code>curve25519-dalek 4.1.3</code> and <code>
zeroize 1.9.0</code>. Cargo.lock records 146 packages total. This is a lockfile graph, not proof all packages are built
for an Apple target or linked into the release
artifact. [direct dependency declarations](../../ref/sources/em_proxy/Cargo.toml#L8-L21) · [BoringTun lock entry](../../ref/sources/em_proxy/Cargo.lock#L83-L105) · [EMProxy lock entry](../../ref/sources/em_proxy/Cargo.lock#L295-L307) · [selected crypto lock entries](../../ref/sources/em_proxy/Cargo.lock#L715-L727) · [X25519/zeroize lock entries](../../ref/sources/em_proxy/Cargo.lock#L1282-L1301)

**UNVERIFIED:** Cargo.lock does not carry crate license declarations. The source audit did not inspect registry crate
sources, compute target-specific compiled graphs, or inspect the XCFramework’s linked contents. No dependency
vulnerability scan was run.

## 6. EMProxy functional architecture

**CONFIRMED:** The native data path is a UDP WireGuard endpoint and IPv4 address reflector. The project README calls it
a transparent interface-level TCP proxy and describes a local WireGuard server, but the actual Rust path does not create
or forward TCP
sockets. [README](../../ref/sources/em_proxy/README.md#L7-L16) · [native UDP and BoringTun path](../../ref/sources/em_proxy/src/lib.rs#L102-L189)

~~~mermaid
flowchart LR
    WG[External WireGuard client] -->|encrypted WireGuard UDP datagrams| UDP[EMProxy IPv4 UDP socket]
    UDP --> TUN[BoringTun Tunn decapsulate]
    TUN -->|handshake response| UDP
    TUN -->|decrypted IPv4 packet| SWAP[Swap IPv4 source and destination bytes]
    SWAP --> ENC[BoringTun Tunn encapsulate]
    ENC -->|WireGuard UDP to datagram sender| UDP
    TUN -->|decrypted IPv6 packet| DROP[Log and ignore]
    APP[SideStore or Minimuxer] -->|start/stop C ABI| UDP
~~~

There is no source path from EMProxy to a Lockdown socket, RSD service, dynamic service port, USBMux device, gateway, or
Network Extension. The IP packet’s address words are swapped and sent back through the same WireGuard peer endpoint; the
code does not select a device-service destination. The role and usefulness of this reflection behavior for a particular
external VPN client remain a runtime question.

## 7. Native networking implementation

| Stage             | Confirmed implementation                                                                                                               | Limits/evidence                                                                                         |
|-------------------|----------------------------------------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------|
| Bind              | <code>UdpSocket::bind(SocketAddrV4)</code> executes synchronously before start returns                                                 | Any parsed IPv4 socket address is accepted by Rust; there is no loopback-only check                     |
| Receive           | One worker thread repeatedly sets a 5 ms read timeout and receives into a 2048-byte array                                              | One socket and one Tunn instance; datagrams larger than the buffer have no explicit truncation handling |
| WireGuard peer    | <code>Tunn::new</code> receives a fixed server private key and fixed client public key                                                 | No per-peer configuration API; one Tunn instance                                                        |
| Handshake/control | <code>decapsulate(Some(endpoint.ip()), datagram, buffer)</code>; <code>WriteToNetwork</code> output is sent to the packet’s UDP sender | BoringTun owns WireGuard parsing/cryptographic behavior; response-send errors are only logged           |
| IPv4 data         | Swap byte offsets 12–15 with 16–19, encapsulate into a 2048-byte output buffer, send to the same UDP endpoint                          | No TCP/UDP socket, packet queue, flow table, service forwarding, or destination selection               |
| IPv6 data         | Log “IPv6 packet ignored”                                                                                                              | Not forwarded or converted                                                                              |
| Stop              | Send on an mpsc channel; worker checks it after receive handling; caller joins the thread                                              | No socket close/wakeup path; see §§16 and 18                                                            |

No TCP listener, UDP forwarding socket, socket reuse option, route manipulation, VPN interface, DNS resolver, TCP stream
framing, retransmission, packet reassembly, connection table, configurable timeout/retry policy, or application-level
backpressure appears in EMProxy source. The UDP sender address is reused as the response
destination. [bind, buffers, decapsulation and outcomes](../../ref/sources/em_proxy/src/lib.rs#L102-L189) · [loop termination](../../ref/sources/em_proxy/src/lib.rs#L190-L222)

## 8. Packet-processing behavior and correctness

**CONFIRMED:** EMProxy delegates encrypted WireGuard datagram processing to BoringTun. On BoringTun’s <code>
WriteToTunnelV4</code> outcome, EMProxy mutates only the returned packet’s two IPv4 address fields. It ignores the
provided destination-address value, does not parse the IPv4 header itself, does not inspect protocol number/TCP or UDP
headers, and does not explicitly verify or recalculate
checksums. [packet outcome handling](../../ref/sources/em_proxy/src/lib.rs#L132-L189)

| Property                               | Source finding                                                                                                                                                                                                                                                     |
|----------------------------------------|--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| IPv4 header/total length/header length | No EMProxy-level validation found. Any such validation is delegated to BoringTun and is not established from this repository alone.                                                                                                                                |
| TCP and UDP                            | No transport-header parsing, port rewrite, socket proxy, stream-state tracking, or service selection.                                                                                                                                                              |
| Address rewriting                      | Only source/destination IPv4 address bytes are exchanged. No ports are exchanged.                                                                                                                                                                                  |
| Checksums                              | No checksum helper or explicit recalculation in EMProxy. Swapping the two 32-bit address words preserves their one’s-complement sum in the usual IPv4/TCP/UDP checksum pseudo-headers, but the project has no test asserting resulting packet correctness.         |
| Fragments                              | No fragmentation detection or reassembly. Each BoringTun IPv4 result is reflected independently.                                                                                                                                                                   |
| IPv6                                   | Explicitly ignored.                                                                                                                                                                                                                                                |
| Oversize/truncation                    | Fixed receive and transmit buffers are 2048 bytes; there is no explicit handling based on a reported truncated datagram. The actual OS/BoringTun behavior for malformed or oversized input is unverified.                                                          |
| Malformed inner packet                 | No EMProxy-specific parser/length checks. A short returned slice would make the fixed-index swaps panic; whether BoringTun can return such a slice is not established by the vendored source, so this is a conditional code-path concern, not a confirmed exploit. |

This is not evidence of a correct general-purpose TCP proxy. The only demonstrated source-level operation is
address-word swapping followed by WireGuard re-encapsulation. No tests here validate checksums, ports, fragments,
malformed packets, IPv6, or service connectivity.

## 9. Minimuxer integration

The package declares the <code>EMProxy</code> XCFramework binary target and lists it as a dependency of the Minimuxer
target. <code>Sources/EMProxyImpl.swift</code> imports its module. Minimuxer creates an <code>EMProxyImpl</code> with
its singleton composition graph and exposes it through <code>MinimuxerFacade.emproxy</code>; the core’s normal
start/stop lifecycle does not call it
internally. [package target](../../ref/SideStore/Dependencies/minimuxer/Package.swift#L25-L47) · [construction and public protocol](../../ref/SideStore/Dependencies/minimuxer/Sources/MinimuxerApi.swift#L163-L212) · [instance wiring](../../ref/SideStore/Dependencies/minimuxer/Sources/MinimuxerApi.swift#L250-L311)

~~~mermaid
sequenceDiagram
    participant App as SideStore wrapper
    participant Swift as Minimuxer EMProxyImpl
    participant FFI as Native C ABI
    participant Rust as EMProxy worker
    App ->> Swift: setHandshakeClient(host, port, enabled)
    App ->> Swift: start(host, port)
    Swift ->> FFI: start_emotional_damage(address)
    FFI ->> Rust: parse IPv4 address, bind UDP, spawn thread
    Rust -->> FFI: start returns after bind and thread spawn
    Swift ->> App: TCP route probes (best effort, not native readiness API)
    App ->> Swift: stop()
    Swift ->> FFI: stop_emotional_damage()
    FFI ->> Rust: signal channel, join worker
~~~

Swift <code>start</code> requires a handshake configuration to have been set, calls native start on a dispatched queue,
then either attempts a TCP probe to the configured host or probes candidate <code>utun</code> peer addresses. These
probes are best-effort: timeout is logged rather than returned as a thrown start failure; a refused TCP connection is
treated as evidence that the route reached the peer. That result does not authenticate a device or confirm a service
protocol. [start and probe selection](../../ref/SideStore/Dependencies/minimuxer/Sources/EMProxyImpl.swift#L57-L118) · [probe loops and success interpretation](../../ref/SideStore/Dependencies/minimuxer/Sources/EMProxyImpl.swift#L141-L255)

## 10. Swift/native FFI contract

### Exhaustive Rust export and Swift-consumption inventory

| Native symbol                       | C/Rust contract                                                                                                                | Pinned Swift use                                | Ownership/threading/failure                                                                                                                                                                                                                               |
|-------------------------------------|--------------------------------------------------------------------------------------------------------------------------------|-------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| <code>set_log_callback</code>       | C function pointer taking integer level and borrowed C string, returning bool; nullable callback; native function returns void | Called in <code>EMProxyImpl.init</code>         | Global callback pointer guarded by a mutex. Messages are valid only during callback invocation because the native <code>CString</code> is local. Swift copies with <code>String(cString:)</code>. Callback runs on the native worker when logging there.  |
| <code>start_emotional_damage</code> | <code>const char *</code> bind address to <code>c_int</code> status                                                            | Called by Swift with a Swift string address     | Rust checks null, reads a NUL-terminated string with <code>CStr</code>, requires UTF-8, parses IPv4 <code>SocketAddrV4</code>, binds and stores process-global handle. Status codes: 0, -1 null, -2 UTF-8, -3 address parse, -4 bind, -5 fixed-key parse. |
| <code>stop_emotional_damage</code>  | No args to <code>c_int</code> status                                                                                           | Called by Swift                                 | Process-global handle; signal then synchronous thread join. Statuses: 0, -1 no running handle, -2 signal failure, -3 join error. Join may not return if worker never checks stop.                                                                         |
| <code>test_emotional_damage</code>  | Declared in public header as timeout-to-int                                                                                    | **Not called; no Rust definition/export found** | If called against a binary built from this source alone, link availability is not established and is expected to fail unless an uninspected artifact supplies it.                                                                                         |

Evidence: [native exports and global state](../../ref/sources/em_proxy/src/lib.rs#L18-L56) · [start/stop definitions](../../ref/sources/em_proxy/src/lib.rs#L224-L286) · [public header declarations](../../ref/sources/em_proxy/include/EMProxy/em_proxy.h#L9-L48) · [Swift calls](../../ref/SideStore/Dependencies/minimuxer/Sources/EMProxyImpl.swift#L57-L137)

The Swift wrapper maps documented native error values into <code>EMProxyError</code>. It does not pass a native handle;
all clients share one Rust global listener. It does not call or rely on <code>test_emotional_damage</code>. Swift string
bridging keeps the bind string alive for the synchronous imported C call; Rust does not retain that pointer. The
callback API has no context pointer or per-instance ownership
mechanism. [Rust C string use](../../ref/sources/em_proxy/src/lib.rs#L232-L259) · [Swift error mapping](../../ref/SideStore/Dependencies/minimuxer/Sources/EMProxyImpl.swift#L87-L137)

**Header mismatch:** the header’s stop comment omits the -3 join-error result that the Rust implementation returns and
Swift maps. The “blocks until Wireguard is ready” header declaration has no corresponding implementation in the pinned
Rust
tree. [header](../../ref/sources/em_proxy/include/EMProxy/em_proxy.h#L32-L48) · [Rust stop return](../../ref/sources/em_proxy/src/lib.rs#L262-L285)

## 11. SideStore integration

SideStore’s feature preference <code>enableEMPforWireguard</code> is initialized to false. When enabled, the boot path
calls <code>startEMProxy ()</code> before starting Minimuxer; the background refresh path has a separate optional start.
Developer diagnostics also exposes explicit start/stop actions. The cellular-refresh path rejects the combination when
EMProxy/WireGuard is
enabled. [default value and preference](../../ref/SideStore/AltStore/Core/Extensions/UserDefaults+AltStore.swift#L550-L560) · [preference accessor](../../ref/SideStore/AltStore/Core/Extensions/UserDefaults+AltStore.swift#L121-L123) · [boot path](../../ref/SideStore/SideStore/AppBootManager.swift#L33-L52) · [background path](../../ref/SideStore/SideStore/Core/Operations/StandaloneOperations/BackgroundRefreshAppsOperation.swift#L60-L82) · [cellular restriction](../../ref/SideStore/SideStore/Core/DeviceApi/MinimuxerWrapper.swift#L207-L216)

The wrapper binds to the configured host and port; defaults flow from Minimuxer constants to <code>127.0.0.1:
51820</code>. It sets the handshake probe host from the user override or observed tunnel peer and uses the Lockdown port
(62078), then asks Minimuxer to start. The <code>bind_addr</code> argument is only format-checked by the app wrapper;
actual host and port are taken from <code>
ConnectionConfig</code>. [app constants](../../ref/SideStore/SideStore/AppConstants.swift#L26-L35) · [connection defaults](../../ref/SideStore/SideStore/Views/Settings/Advanced/Connection/ConnectionConfig.swift#L12-L71) · [wrapper](../../ref/SideStore/SideStore/Core/DeviceApi/EMProxyWrapper.swift#L12-L57) · [Minimuxer defaults](../../ref/SideStore/Dependencies/minimuxer/Common/MinimuxerConstants.swift#L11-L27)

**Four distinct states:**

1. **Dependency declared:** always, because Minimuxer’s package target depends on the binary.
2. **Swift object initialized:** when the Minimuxer singleton is created; its initializer installs the process-global
   callback.
3. **Native listener activated:** only after a caller invokes start.
4. **VPN/device connectivity established:** **not proven by native start**. Swift probes can time out and still return
   from start; only a live gateway/service operation can establish its own readiness.

Search found no application boot/shutdown call to <code>stopEMProxy</code>; the visible application stop call is the
developer diagnostic action. The background path starts it, and the Minimuxer core stop contract leaves it outside core
teardown. It therefore remains running until explicitly stopped or the app process
exits. [application start/stop call sites](../../ref/SideStore/SideStore/Core/DeviceApi/EMProxyWrapper.swift#L12-L57) · [Minimuxer lifecycle audit](MINIMUXER.md#11-vpn-and-transport-architecture)

## 12. SideStore versus AltSideStore

| Area                        | SideStore at <code>cd26085</code>                    | AltSideStore at <code>b71105e</code>                                                     | Finding                                                    |
|-----------------------------|------------------------------------------------------|------------------------------------------------------------------------------------------|------------------------------------------------------------|
| Minimuxer pin               | <code>12be70d</code>                                 | <code>12be70d</code>                                                                     | Same audited package and native binary declaration         |
| Native wrapper              | <code>EMProxyWrapper.swift</code>                    | Same SHA-256 and same content                                                            | No wrapper-specific divergence found                       |
| Host/port defaults          | <code>127.0.0.1:51820</code>                         | Same config/default source                                                               | No different endpoint default found                        |
| Feature default             | <code>enableEMPforWireguard = false</code>           | Same default                                                                             | Off by default in both                                     |
| Boot activation             | Start when setting is enabled before Minimuxer start | Start when setting is enabled after pairing content is parsed and before Minimuxer start | Placement differs with boot/pairing flow; gate is the same |
| Background refresh          | Conditional start when feature enabled               | Same conditional feature path                                                            | No EMProxy policy difference found                         |
| Cellular refresh            | Rejects use when feature enabled                     | Same restriction                                                                         | No difference relevant to EMProxy found                    |
| Gateway or service protocol | Selected by Minimuxer gateway and pairing flow       | Selected by Minimuxer gateway and pairing flow                                           | EMProxy does not replace either path                       |

The application repositories contain unrelated differences, so this comparison is limited to EMProxy-related paths and
settings. It does not attribute AltSideStore-specific surrounding code to official
SideStore. [SideStore boot](../../ref/SideStore/SideStore/AppBootManager.swift#L33-L52) · [AltSideStore boot](../../ref/AltSideStore/SideStore/AppBootManager.swift#L124-L165) · [both wrappers](../../ref/SideStore/SideStore/Core/DeviceApi/EMProxyWrapper.swift#L12-L57) · [AltSideStore defaults](../../ref/AltSideStore/AltStore/Core/Extensions/UserDefaults+AltStore.swift#L550-L560)

## 13. WireGuard compatibility

**CONFIRMED:** EMProxy depends on an external WireGuard-speaking client to send encrypted UDP datagrams to its bound
socket. The Rust code implements the server side with BoringTun and a fixed keypair/peer identity. The checked-in sample
configuration uses interface address <code>10.7.0.10/24</code>, allowed range <code>10.7.0.0/24</code>, and
endpoint <code>127.0.0.1:51820</code>; it therefore documents a specific local setup, not arbitrary routes. <code>
keys/emp.conf</code> (tracked sample; private field omitted
here) · [fixed key load and Tunn construction](../../ref/sources/em_proxy/src/lib.rs#L64-L109) · [UDP endpoint](../../ref/sources/em_proxy/src/lib.rs#L111-L118)

EMProxy does not create the external WireGuard client, tunnel interface, route, or Network Extension. Its source accepts
an IPv4 bind endpoint; it does not guarantee that packets to arbitrary peers or service addresses will reach a device.
The Swift “handshake client” is a TCP reachability probe to a configured tunnel peer/port; it is not a WireGuard client
implementation. The source uses Lockdown TCP port 62078 as a default probe target in the app wrapper, but does not speak
Lockdown. The settings UI can accept an IPv6 bind address when its developer option is enabled, but the native function
parses <code>SocketAddrV4</code>; such an address therefore fails at native parsing rather than gaining IPv6
support. [Minimuxer probe implementation](../../ref/SideStore/Dependencies/minimuxer/Sources/EMProxyImpl.swift#L141-L255) · [Lockdown and EMProxy constants](../../ref/SideStore/Dependencies/minimuxer/Common/MinimuxerConstants.swift#L11-L27) · [app wrapper](../../ref/SideStore/SideStore/Core/DeviceApi/EMProxyWrapper.swift#L25-L37) · [UI IPv6 validation](../../ref/SideStore/SideStore/Views/Settings/Advanced/Connection/ConnectionConfigView.swift#L303-L319) · [native IPv4 parser](../../ref/sources/em_proxy/src/lib.rs#L232-L251)

**Not established:** compatibility with every WireGuard application, iOS version, AllowedIPs configuration, tunnel
route, or Lockdown service. Fixed keys, IPv4-only bind, one configured peer, reflected packets, and absent port/service
forwarding make “arbitrary WireGuard routing” an unsupported assumption.

## 14. LocalDevVPN relationship and compatibility matrix

The existing byStore product decision keeps LocalDevVPN external and does not embed a NetworkExtension VPN provider.
LocalDevVPN creates its own packet-tunnel interface; EMProxy does not. The LocalDevVPN audit explicitly records EMProxy
as optional and not a prerequisite for ordinary LocalDevVPN
transport. [LocalDevVPN audit](LOCALDEVVPN.md#15-emproxy-relationship) · [external provider and routing findings](LOCALDEVVPN.md#6-network-extension-implementation)

| Arrangement                              | What source establishes                                                                                    | What it does not establish                                                                    |
|------------------------------------------|------------------------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------|
| LocalDevVPN without EMProxy              | Separate VPN/provider architecture; SideStore can leave EMProxy feature false and use its selected gateway | Any specific physical-device or service success in this audit                                 |
| LocalDevVPN with EMProxy enabled         | The app can start EMProxy independently before Minimuxer; the two tunnel routes are not coupled in source  | That the two tunnel routes, address spaces, or traffic paths interoperate                     |
| External WireGuard client plus EMProxy   | The intended optional compatibility topology: client sends WireGuard UDP to the local EMProxy server       | End-to-end Lockdown, RSD, installation, or refresh success                                    |
| EMProxy without any VPN client/interface | It can bind its UDP socket and process incoming packets if any arrive                                      | It cannot create a route/interface or make a device-service endpoint reachable                |
| Arbitrary VPN or route                   | EMProxy’s native bind address can be configured as IPv4                                                    | No generic VPN discovery, routing, endpoint, authentication, or service bridge is implemented |

These layers must remain distinct: a VPN interface supplies a route; EMProxy reflects packets for its WireGuard
endpoint; the device gateway opens Lockdown/RSD services; pairing material authenticates the device relationship. An
active VPN or an EMProxy “ready” log does not establish authenticated device-service readiness.

## 15. Device-service and gateway boundaries

EMProxy contains no references to IDevice, libimobiledevice, RemotePairingKit, Lockdown, RSD, AFC, Installation Proxy,
misagent, pairing files, service ports, or gateway protocols. Its only service-related integration value is that Swift
may probe the peer at the Lockdown port to cause/observe routing. The actual gateway remains Minimuxer’s selected
IDevice or libimobiledevice
backend. [Minimuxer gateway selection](../../ref/SideStore/Dependencies/minimuxer/Sources/MinimuxerApi.swift#L241-L248) · [EMProxy source outcomes](../../ref/sources/em_proxy/src/lib.rs#L132-L189)

**INFERRED:** Removing EMProxy from the byStore default route does not remove pairing or service readiness when the
independent LocalDevVPN route and gateway are present. Conversely, including EMProxy does not supply pairing, device
identity, service discovery, Lockdown session authentication, or Remote Pairing/RSD capability.

## 16. Lifecycle and concurrency

| Concern               | Source behavior                                                                                                                               |
|-----------------------|-----------------------------------------------------------------------------------------------------------------------------------------------|
| Native thread/runtime | One standard Rust thread is spawned; no async runtime is created.                                                                             |
| Shared state          | One lazy global mutex stores an optional server handle; another protects one global callback.                                                 |
| Duplicate start       | While the handle exists, start returns success without validating or applying a new bind address.                                             |
| Stop                  | Global mutex remains held while the channel is signaled and worker thread joined.                                                             |
| Worker cancellation   | Checked after a receive outcome; receive uses a 5 ms timeout in normal operation. Some error branches continue before the cancellation check. |
| Multiple clients      | One Tunn object with a fixed peer key; UDP datagrams are processed serially by one worker.                                                    |
| Swift dispatch        | Start/stop FFI calls run through a dispatched asynchronous wrapper; cancellation of the Swift task is not wired to native cancellation.       |
| App lifecycle         | App-level start paths exist; no general boot teardown call to stop was found.                                                                 |

If setting the UDP read timeout repeatedly fails, the worker logs and immediately continues before checking its stop
channel. If a persistent non-timeout receive error occurs, the worker sleeps then also continues before the stop check.
In either condition, stop can wait indefinitely at <code>join</code>, while holding the global mutex. This is a
source-visible conditional hang, not a demonstrated runtime
deadlock. [worker loop](../../ref/sources/em_proxy/src/lib.rs#L120-L214) · [native stop/join](../../ref/sources/em_proxy/src/lib.rs#L262-L285) · [Swift FFI dispatcher](../../ref/SideStore/Dependencies/minimuxer/Common/FFIDispatcher.swift#L11-L29)

No explicit Rust atomic state, restart state machine, socket shutdown primitive, or native cancellation token exists. A
dropped channel sender eventually causes worker exit only after it reaches the channel check; the join handle is not
joined by a custom drop implementation.

## 17. FFI, memory safety, and ownership

The exported ABI is small, but its contract has gaps:

- The address is a borrowed, NUL-terminated C string. Null is checked, but arbitrary invalid pointers or unterminated
  memory remain caller-side undefined behavior under <code>CStr::from_ptr</code>.
- Rust copies/uses the string during the synchronous call and does not retain the pointer.
- The callback receives a pointer into a temporary native CString; a callback must copy it during the call. The Swift
  wrapper does so.
- There is no native instance pointer or user-data value. State is process-global; concurrent clients share one listener
  and logging callback.
- The Rust exports are <code>unsafe extern "C"</code>, but there is no <code>catch_unwind</code>. The fixed key slicing
  and packet byte swaps can panic if their assumed lengths fail. A panic in a Rust <code>extern "C"</code> call is not a
  recoverable error contract; worker-thread panic instead becomes a failed join.
- The only explicitly unsafe operations in the reviewed source are callback invocation and C-string access; no raw
  packet pointer is exposed to Swift.

Swift correctly uses the numeric statuses for start/stop and does not retain native pointers. It has no cancellation
bridge for native stop, cannot distinguish “socket bound” from “device ready” through the native ABI, and does not call
the header-only readiness function.
Evidence: [C ABI implementation](../../ref/sources/em_proxy/src/lib.rs#L28-L55) · [address handling](../../ref/sources/em_proxy/src/lib.rs#L232-L259) · [Swift bridge](../../ref/SideStore/Dependencies/minimuxer/Sources/EMProxyImpl.swift#L66-L137)

## 18. Security findings

No P0/P1 issue is established by this static source review. These findings are conditional where noted; exploitability
and service-level impact have not been demonstrated.

| ID / priority   | Classification and evidence                                                                                                                                                                | Trigger and impact                                                                                                                                                                                                                                                                                                                                                                                    | Existing mitigation / uncertainty                                                                                                                                                             | Recommendation                                                                                                                                                                                                            |
|-----------------|--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| EMP-SEC-01 · P2 | **CONFIRMED source exposure; conditional network risk.** Fixed server-private and peer-public strings are compiled from tracked files; the repository also tracks client key/config files. | Every build uses the same fixed WireGuard identities. If configured to bind a non-loopback address and reachable by a party with the corresponding client private credential, the endpoint accepts that peer and reflects its packets. Correspondence between the tracked client private key and loaded client public key was not cryptographically checked here; device-service impact is not shown. | App defaults to 127.0.0.1; user-configurable bind host is accepted without native loopback enforcement. The exact behavior on iOS interfaces and local-network access controls is unverified. | Generate per-install key material or require a user-owned peer; default and enforce loopback; reject wildcard/non-loopback binds unless explicitly designed and authorized; avoid shipping a reusable client private key. |
| EMP-SEC-02 · P2 | **CONFIRMED conditional liveness risk.** Read-timeout setup and non-timeout receive-error branches bypass the stop-channel check.                                                          | If either condition persists, stop joins a worker that does not observe cancellation and can block indefinitely.                                                                                                                                                                                                                                                                                      | Normal timeout/read path polls stop every iteration; no runtime failure injection was performed.                                                                                              | Configure timeout once before thread spawn; use a wakeable socket/explicit shutdown and check cancellation on every error path; bound join duration.                                                                      |
| EMP-SEC-03 · P2 | **CONFIRMED API mismatch.** Header declares <code>test_emotional_damage</code>; no matching Rust export exists. Stop’s header omits -3.                                                    | A downstream caller may compile against a declared API that the pinned library cannot link; error mapping can be incomplete.                                                                                                                                                                                                                                                                          | Pinned Minimuxer does not call the missing function and maps stop -3. Artifact has not been inspected.                                                                                        | Generate/validate the header from the exact Rust exports and add an ABI symbol test before shipping.                                                                                                                      |
| EMP-SEC-04 · P2 | **CONFIRMED protocol coverage limit.** IPv6 results are explicitly ignored; receive and transmit buffers are fixed at 2048 bytes.                                                          | IPv6 or oversized/tuncated traffic will not have the same behavior as IPv4 within-buffer traffic; service connectivity may fail silently or by log only.                                                                                                                                                                                                                                              | IPv6 discard is logged. No packet-level tests cover these cases.                                                                                                                              | Define supported MTU/address-family contract, reject unsupported configuration explicitly, and add packet-boundary tests.                                                                                                 |
| EMP-SEC-05 · P3 | **CONFIRMED diagnostic gap.** Native send and decapsulation failures are logged; Swift’s post-start probe timeout is not thrown.                                                           | UI/task callers can observe start success while the route is absent or not ready; troubleshooting may misattribute later Lockdown errors.                                                                                                                                                                                                                                                             | Error logs exist and app gateway readiness is separate. Runtime log persistence is outside scope.                                                                                             | Return structured readiness phases and distinguish bound, handshake, route, paired-device, and service results.                                                                                                           |

Fixed keys are not reproduced in this document. The source path evidence
is [key embedding](../../ref/sources/em_proxy/src/lib.rs#L64-L109), [UDP bind](../../ref/sources/em_proxy/src/lib.rs#L111-L118), [error/cancellation branches](../../ref/sources/em_proxy/src/lib.rs#L120-L214),
and [ABI declarations](../../ref/sources/em_proxy/include/EMProxy/em_proxy.h#L9-L48).

## 19. Error handling and diagnostics

The native layer returns a small integer only for startup and shutdown. Runtime decapsulation and send failures are
logged from the worker and do not transition the public handle to a reported failed state. The Swift wrapper converts
start/stop integers into <code>EMProxyError</code>; later TCP probes log states and eventually time out without
throwing. Device gateway and Lockdown errors are separate higher
layers. [native handling](../../ref/sources/em_proxy/src/lib.rs#L111-L199) · [Swift mapping/probing](../../ref/SideStore/Dependencies/minimuxer/Sources/EMProxyImpl.swift#L87-L255)

~~~mermaid
flowchart TD
    A[Operation fails] --> B{Did UDP bind/start fail?}
    B -->|Yes| C[Inspect native start status: address, bind, fixed-key parse]
    B -->|No| D{Did Swift route probe succeed?}
    D -->|No or timed out| E[Check external VPN state, route, peer address, allowed IPs, port]
    D -->|Yes/refused accepted| F[This proves at most TCP reachability to probe endpoint]
    F --> G{Does gateway/service readiness succeed?}
    G -->|No| H[Inspect pairing material, Lockdown/RSD handshake, service port, gateway errors]
    G -->|Yes| I[Continue to operation-specific install/refresh result]
~~~

The flow intentionally does not equate a native “Ready!!” log, an active VPN interface, or a refused TCP probe with an
authenticated device connection.

## 20. BrokenPipe investigation

The historical error was:

> VPN Connection Error: Lockdown session failed: Socket (Os { code: 32, kind: BrokenPipe, message: "Broken pipe" })

**UNVERIFIED root cause:** EMProxy could be in the network route only if the optional WireGuard setting is enabled and
the relevant connection traverses that tunnel. The native source has no Lockdown socket or session code, so this error
cannot be attributed to EMProxy from the source alone. A Lockdown BrokenPipe means the higher-level socket/session
ended; it does not identify whether the cause was a route reset, device service closure, stale pairing/session, VPN
transition, or another transport failure.

To establish causality, capture a timestamped path showing: feature setting; selected transport and gateway; VPN
interface/peer/route state; whether a TCP connection to the Lockdown endpoint completed; EMProxy bind/handshake/probe
logs; gateway endpoint and native error; and whether the same pairing/service works with EMProxy disabled on the same
route. Do not reset pairing or certificates as a diagnostic shortcut. The historical error is distinct from EMProxy’s
own UDP send/receive, decapsulation, bind, and stop
errors. [EMProxy error logging](../../ref/sources/em_proxy/src/lib.rs#L111-L199) · [Minimuxer Lockdown port and probe logic](../../ref/SideStore/Dependencies/minimuxer/Common/MinimuxerConstants.swift#L11-L27) · [gateway selection](../../ref/SideStore/Dependencies/minimuxer/Sources/MinimuxerApi.swift#L241-L248)

## 21. XCFramework packaging and provenance

**CONFIRMED source recipe:** Cargo emits static libraries; <code>just xcframework</code> combines five arm64 static
libraries into <code>EMProxy.xcframework</code>: iOS device, iOS simulator, tvOS device, tvOS simulator, and macOS. iOS
and tvOS build commands set deployment target 15.0. Minimuxer’s package declares iOS 14, so the source recipe and
package platform declarations should be reconciled against the actual artifact’s minimum OS metadata. The workflow
triggers for pushes to develop/main/master, version tags, pull requests, and manual dispatch; its macOS job builds,
zips, prints SHA-256, and uploads an artifact, while the tag release job attaches the archive and checksum
file. [crate type](../../ref/sources/em_proxy/Cargo.toml#L23-L24) · [justfile](../../ref/sources/em_proxy/justfile#L1-L28) · [workflow triggers/build](../../ref/sources/em_proxy/.github/workflows/ci.yml#L1-L56) · [release workflow](../../ref/sources/em_proxy/.github/workflows/ci.yml#L57-L119) · [Minimuxer platforms](../../ref/SideStore/Dependencies/minimuxer/Package.swift#L1-L10)

Minimuxer’s manifest declares the v0.9.3 archive URL and SHA-256 <code>
3998789c38d09b55e488d46e31897affc7bbcb9c244d7a9d5b2d5cf6afd916c3</code>. The static source checkout and tag match; the
archive was not downloaded, so its hash, architecture slices, symbols, deployment metadata, headers, or key contents
were not checked. The workflow alone does not prove reproducible builds or bind a specific archive to this commit with
an attestation. [Minimuxer binary declaration](../../ref/SideStore/Dependencies/minimuxer/Package.swift#L25-L30)

To verify source-to-binary correspondence later: obtain the exact archive without replacing the pin; check its checksum
against the package manifest; inspect the XCFramework plist/slices and exported symbols; record compiler, Rust
toolchain, SDK, target flags, and workflow run; rebuild from this commit in a controlled environment; compare
archive/library hashes or reproducible object outputs; audit embedded strings/key material and linked dependencies.
Until then correspondence remains **UNVERIFIED**.

## 22. Licensing and redistribution

**CONFIRMED:** The pinned repository contains the GNU Affero General Public License version 3 text in <code>
LICENSE</code>. The manifest does not include an SPDX/license field. The source license text and copyright headers are
source evidence; they do not by themselves establish the full license set, notices, or obligations of the unretrieved
XCFramework. [license title](../../ref/sources/em_proxy/LICENSE#L1-L14) · [manifest](../../ref/sources/em_proxy/Cargo.toml#L1-L24)

Cargo.lock pins BoringTun and its transitive cryptographic/networking packages, but the lockfile has no license metadata
and their crate license texts were not inspected. The release artifact’s static-link contents are also unknown. Before
distributing EMProxy, preserve the AGPL text and upstream attribution, inventory all selected dependency
notices/licenses, establish source correspondence, and obtain legal review for the combined static-linked product and
source-offer requirements. This is a compliance gate, not a legal conclusion.

## 23. Existing tests and coverage gaps

| Test                                                            | Intended coverage                                                                                                                                  | Dependencies/limits                                                                                                                             |
|-----------------------------------------------------------------|----------------------------------------------------------------------------------------------------------------------------------------------------|-------------------------------------------------------------------------------------------------------------------------------------------------|
| EMProxy Rust <code>tests/test_proxy.rs::pls_yeet</code>         | Starts the proxy on 127.0.0.1:51820, opens a TCP listener on 0.0.0.0:3000, connects to 10.7.0.1:3000, transfers random payloads and compares bytes | Requires a matching external route/interface; test is not self-contained from checked-in source. It was not run.                                |
| Minimuxer <code>testEMProxyWireGuardDeviceHandshake</code>      | Expects a configured real WireGuard VPN route, starts a dummy TCP listener, sends “Hello World” through a peer address, and waits for payload      | Relies on external VPN configuration and Network.framework/runtime routing. Not run.                                                            |
| Minimuxer <code>testEMProxyWireGuardServerHandshake_v040</code> | Sends a handcrafted WireGuard initiation to loopback and verifies/decrypts handshake response, then sends keepalive                                | Uses a fixed test private-key fixture and custom BLAKE2s/crypto helper code; covers one handshake path, not general packet forwarding. Not run. |

No test source covers systematic IPv4 parsing/rewrite/checksum, IPv6 behavior, fragments, malformed or oversized
datagrams, multiple peers, flooding/resource limits, repeated start/stop, forced socket errors, Swift ABI symbol
completeness, cancellation, application foreground/background transitions, VPN switching, pairing, Lockdown, RSD,
installation, misagent/profile refresh, or physical-device
interoperability. [Rust test](../../ref/sources/em_proxy/tests/test_proxy.rs#L12-L90) · [Minimuxer tests](../../ref/SideStore/Dependencies/minimuxer/Tests/EMProxyTests.swift#L39-L109) · [handshake test](../../ref/SideStore/Dependencies/minimuxer/Tests/EMProxyTests.swift#L111-L230)

## 24. byStore architecture options

| Option                                                                                | Functional necessity                                                                                         | Cost/risk                                                                                                                             | Assessment                                                                                           |
|---------------------------------------------------------------------------------------|--------------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------|
| A — Exclude EMProxy; use external LocalDevVPN-compatible routing and selected gateway | No source evidence that EMProxy is needed for the selected default LocalDevVPN route                         | Lowest native dependency, listener, key, licensing, provenance, and lifecycle burden; still requires route/service acceptance testing | **Recommended baseline.** Matches the established external VPN decision and default-off app setting. |
| B — Optional adapter behind a transport interface                                     | Potentially useful only for an alternative WireGuard setup matching EMProxy’s server/key/address assumptions | Adds native static binary, security surface, licensing/provenance work, dual transport tests, start/stop ownership                    | Defer until a concrete supported client/configuration and real-device success are demonstrated.      |
| C — Required default transport                                                        | No source evidence of necessity; EMProxy does not create the VPN or device gateway                           | Highest complexity and failure coupling; makes every default install path depend on fixed-key WG behavior and unverified binary       | **Do not select.** Dependency presence in Minimuxer is not proof of functional necessity.            |

## 25. Recommended minimal transport contract

**PROPOSED:** Keep transport concerns separate from pairing and device-service operations. A future byStore transport
adapter should expose:

| Contract                 | Required behavior                                                                                               |
|--------------------------|-----------------------------------------------------------------------------------------------------------------|
| Select transport         | Explicit external transport choice; report which adapter is active                                              |
| VPN readiness            | Separate “app installed”, “interface active”, and “route to endpoint reachable” states                          |
| Endpoint reachability    | Probe the selected endpoint with bounded timeout; do not call a refused TCP socket a successful service session |
| Pairing identity         | Load/validate pairing material independently of VPN state; never infer authentication from route status         |
| Device-service readiness | Ask the selected gateway to establish the required Lockdown/RSD service and report its result separately        |
| Lifecycle                | Idempotent start/stop, process/background ownership, bounded cancellation and cleanup                           |
| Errors                   | Preserve stage, transport, endpoint, native status, gateway protocol, and service error                         |
| Diagnostics              | Redact account/device secrets; record timestamps and state transitions, not packet payloads                     |
| Recovery                 | Retry only classified transient failures; do not reset pairing, certificates, or account state generically      |

An optional EMProxy adapter could implement only the transport side behind this contract. The install/refresh/signing
pipelines should consume a ready device-service abstraction rather than know which VPN or adapter carried packets. No
code is proposed or implemented here.

## 26. Cross-document consistency

| Document                                                                                             | Agreement                                                                                                                                                                    | Qualification or separate follow-up                                                                                                                                                               |
|------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| <code>docs/ref/MINIMUXER.md</code>                                                                   | Identifies the optional in-process WireGuard UDP endpoint, IPv4 address reflection, binary target and lack of VPN-provider role.                                             | §11.2 now states explicitly that the path does not establish a general TCP/service proxy; packet-level behavior, static-key and lifecycle risks are detailed here.                                |
| <code>docs/ref/LOCALDEVVPN.md</code>                                                                 | Correctly treats LocalDevVPN as external and EMProxy as optional/independent, not an ordinary LocalDevVPN prerequisite.                                                      | It explicitly deferred EMProxy protocol analysis; this audit fills that gap. “Handshake proxy” should not imply Lockdown forwarding.                                                              |
| <code>docs/ref/SIDESTORE.md</code>                                                                   | Records the optional feature, separate gateway and external LocalDevVPN; the §17 diagram now shows EMProxy's UDP reflection path without implying device-service forwarding. | The deeper packet behavior, IPv6 handling, fixed-key and lifecycle risks remain in this audit; runtime tests remain unexecuted.                                                                   |
| <code>docs/ref/IDEVICE.md</code>, <code>LIBIMOBILEDEVICE.md</code>, <code>REMOTEPAIRINGKIT.md</code> | Keep EMProxy separate from pairing and device-service implementations; their pins are consistent.                                                                            | No conflicting EMProxy claim found in the inspected mentions.                                                                                                                                     |
| <code>docs/REF.md</code>                                                                             | Correctly listed source pin, package archive/checksum, optional use, and pending artifact verification.                                                                      | Updated only its EMProxy dependency/status and audit entries to distinguish completed static source audit from unverified runtime/binary correspondence and to record the source license finding. |

The later cross-document review corrected the EMProxy wording and diagram in <code>docs/ref/MINIMUXER.md</code> and
<code>docs/ref/SIDESTORE.md</code>, and the dependency map in <code>docs/REF.md</code> continues to distinguish its
source contract from unverified release-artifact and runtime behavior.

## 27. Future validation matrix

Every item below is **NOT EXECUTED** in this source-only task.

| Validation                                      | Status       | Acceptance evidence to capture                                                         |
|-------------------------------------------------|--------------|----------------------------------------------------------------------------------------|
| Native Apple-target build from exact source pin | NOT EXECUTED | Toolchain/SDK/target logs, build result                                                |
| Exported-symbol inspection                      | NOT EXECUTED | Symbols compared with generated/pinned C header; prove missing declaration is resolved |
| XCFramework architecture/slice inspection       | NOT EXECUTED | Info.plist, architectures, platform and minimum OS per slice                           |
| Binary checksum verification                    | NOT EXECUTED | Downloaded archive hash equals SwiftPM checksum                                        |
| Source-to-binary correspondence                 | NOT EXECUTED | Rebuild/provenance/attestation and comparison evidence                                 |
| Swift/native ABI tests                          | NOT EXECUTED | Start, duplicate start, stop, callback, error and missing-symbol cases                 |
| IPv4 packet-processing tests                    | NOT EXECUTED | Address rewrite and checksum invariants for TCP/UDP/ICMP fixtures                      |
| Malformed-input tests                           | NOT EXECUTED | Short headers, invalid lengths, unknown protocols, truncated and oversized datagrams   |
| IPv6 tests                                      | NOT EXECUTED | Explicit unsupported behavior or validated implementation                              |
| Multiple simultaneous flows/clients             | NOT EXECUTED | One-client and concurrency limits measured/documented                                  |
| Repeated start/stop                             | NOT EXECUTED | Idempotence, port reuse, no leaked thread/socket                                       |
| Cancellation and forced receive errors          | NOT EXECUTED | Stop remains bounded on timeout setup/read errors                                      |
| Resource exhaustion/flooding                    | NOT EXECUTED | CPU, memory, log volume, connection/packet rate limits                                 |
| VPN activation                                  | NOT EXECUTED | External client route/interface observation                                            |
| VPN switching                                   | NOT EXECUTED | Recovery and stale endpoint handling                                                   |
| LocalDevVPN compatibility                       | NOT EXECUTED | Separate-vs-combined route behavior on supported devices                               |
| WireGuard compatibility                         | NOT EXECUTED | Exact client config/key/AllowedIPs and end-to-end packet route                         |
| IDevice connectivity                            | NOT EXECUTED | Selected gateway identity/service result                                               |
| Lockdown service readiness                      | NOT EXECUTED | Authenticated Lockdown session after route probe                                       |
| Installation Proxy                              | NOT EXECUTED | Service open and operation outcome                                                     |
| misagent profile refresh                        | NOT EXECUTED | Service open and profile operation outcome                                             |
| Foreground/background transitions               | NOT EXECUTED | Listener and route lifecycle across app suspension/resume                              |
| iOS version compatibility                       | NOT EXECUTED | Device/build matrix including declared min OS and artifact metadata                    |
| Physical-device interoperability                | NOT EXECUTED | Device model/iOS/VPN/gateway/pairing/service evidence                                  |

## 28. Unresolved questions

1. Does the released v0.9.3 archive actually match this source commit, its key inputs, and the recorded checksum?
2. Which Rust, BoringTun, ring, and transitive dependency licenses/notices are present in the built static XCFramework?
3. Does the intended external WireGuard client use the checked-in key/config, and is that credential currently intended
   to be shared across installations?
4. Which exact packet path makes the reflected IPv4 packet useful to the real client/device arrangement? The source
   alone does not establish service forwarding.
5. Does any supported device/iOS/network combination require a non-loopback bind, and what platform policy governs
   access to it?
6. Are the fixed buffers compatible with the supported MTU, and how does the pinned BoringTun version report
   malformed/truncated inner packets?
7. Is the header-only <code>test_emotional_damage</code> declaration stale, or was it intended to be exported by an
   omitted build artifact?
8. Should prior reference-audit wording be amended to distinguish an optional WireGuard endpoint/reflection path from a
   TCP or device-service proxy?

These are validation, provenance, and product-support decisions. The EMProxy source inspection itself is complete enough
to reject it as a required default-path component.

## 29. Source reference index

The evidence paths are local checkouts pinned as recorded in §3. Important source ranges:

- **EMProxy Rust:** <code>src/lib.rs</code> — global state/callback L18–56; key/Tunn setup L64–109; UDP bind and packet
  loop L111–222; C exports L224–286.
- **EMProxy ABI/build:** <code>include/EMProxy/em_proxy.h</code> L9–48; <code>Cargo.toml</code> L1–24; <code>
  justfile</code> L1–28; <code>.github/workflows/ci.yml</code> L10–119.
- **EMProxy tests/keys:** <code>tests/test_proxy.rs</code> L12–90; key file names and sample config at <code>
  keys/</code>. Secret values intentionally omitted.
- **Minimuxer:** <code>Package.swift</code> L25–47; <code>Sources/EMProxyImpl.swift</code> L57–255; <code>
  Sources/MinimuxerApi.swift</code> L163–212 and L250–311; <code>Common/MinimuxerConstants.swift</code> L11–27; <code>
  Common/FFIDispatcher.swift</code> L11–29; <code>Tests/EMProxyTests.swift</code> L39–230.
- **SideStore:** <code>SideStore/AppConstants.swift</code> L26–35; <code>
  SideStore/Core/DeviceApi/EMProxyWrapper.swift</code> L12–57; <code>SideStore/AppBootManager.swift</code>
  L33–52; <code>SideStore/Core/Operations/StandaloneOperations/BackgroundRefreshAppsOperation.swift</code>
  L60–82; <code>SideStore/Core/DeviceApi/MinimuxerWrapper.swift</code> L207–216.
- **AltSideStore:** <code>SideStore/AppBootManager.swift</code> L124–165; <code>
  AltStore/Core/Extensions/UserDefaults+AltStore.swift</code> L121–123 and L550–560.
- **Existing byStore audits:** [MINIMUXER](MINIMUXER.md), [LOCALDEVVPN](LOCALDEVVPN.md), [SIDESTORE](SIDESTORE.md),
  and [dependency matrix](../REF.md).

## 30. Final recommendation

**PROPOSED:** Choose Option A for byStore’s first implementation: exclude EMProxy from the default LocalDevVPN path and
keep VPN routing external. Implement readiness around the selected transport, pairing identity, selected gateway, and
actual device-service session as separate states.

Keep Option B as a future, opt-in adapter only if a specific WireGuard configuration is demonstrated to carry the
required device-service traffic and the fixed-key, bind exposure, cancellation, licensing, and binary-provenance
concerns are resolved. Do not select Option C. No code, binary, or runtime behavior was changed or validated by this
audit.


