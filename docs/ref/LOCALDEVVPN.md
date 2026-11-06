# LocalDevVPN source, network and integration audit

**Scope:** static source review of the exact pinned LocalDevVPN checkout and its pinned SideStore, AltSideStore,
Minimuxer and device-backend consumers. No build, test, package resolution, network request, VPN action, authentication
or device operation was performed.

## 1. Audit metadata and pinned revisions

| Repository                   | Revision inspected                                 | Working tree                           |
|------------------------------|----------------------------------------------------|----------------------------------------|
| byStore workspace            | `38d051cbc283c1cef6f1c0069f944b7f02a1555e` (`dev`) | Clean before this documentation change |
| LocalDevVPN                  | `af3fd697803ada4ac2b8d518358f5ab0a534844c`         | Clean                                  |
| SideStore                    | `cd260851ae99bf1fc946b123db24e89c8cd21dc6`         | Clean                                  |
| AltSideStore                 | `b71105e804ee3184ed840be27d7664a327cb989e`         | Clean                                  |
| Minimuxer                    | `12be70dc2627307a16bfd2dc7a009080d5bec909`         | Clean                                  |
| IDevice                      | `3e55c8486b2057e40c1f74aaaa1155c82341cf76`         | Clean                                  |
| libimobiledevice-xcframework | `0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a`         | Clean                                  |
| EMProxy                      | `6e117e140ca7cff4ff106bdefa18147552a0e592`         | Clean                                  |

The source under `/ref/` is ignored by Git and was left unchanged. This audit uses those checked-out revisions only; it
does not substitute newer upstream versions. See [§24](#24-source-reference-index) for the path, symbol, range and pin
associated with each evidence ID.

## 2. Executive technical summary

- **Verified:** LocalDevVPN is a Swift app plus an embedded `NEPacketTunnelProvider` extension. The provider installs an
  IPv4 route to a configured peer, excludes the default route, reads packets from `packetFlow`, swaps the IPv4 source
  and destination address words, and writes the packets back. It has no source-level remote VPN server, socket
  forwarder, device protocol client, pairing-record parser or authentication implementation. [LV-01] [LV-06]
- **Inferred:** this packet reflection is intended to hairpin app-to-peer traffic back to services on the same iOS
  device. That is consistent with the interface/peer addresses and SideStore's “local loopback” description, but the
  exact kernel delivery and service binding are not established by source alone. [LV-01] [S-01]
- The README describes the product as a local tunnel and says it sends no traffic to external servers. The inspected
  implementation has no remote transport/client, which is consistent with that claim; no packet capture or runtime
  privacy measurement was performed. [LV-01] [LV-07]
- **Verified:** LocalDevVPN's `connected` state means the Network Extension reports connected. SideStore onboarding uses
  interface/address heuristics or a short TCP probe. Minimuxer later checks an endpoint, probes a service port, then
  calls `fetchUDID`; each signal is a distinct readiness layer. [LV-04] [S-01] [M-03] [M-04]
- **Verified:** LocalDevVPN is external to byStore. The minimum integration is app availability detection, user-guided
  activation, route/endpoint checks, and an authenticated IDevice check. byStore should not embed this packet
  tunnel. [LV-06] [B-01]
- **Unverified:** route delivery to Lockdown or RSD services, Network Extension authorization and distribution, iOS 26.4
  interface behavior, lifecycle recovery, and every physical-device workflow. All runtime tests in §22 are **NOT
  EXECUTED**.

## 3. Repository and target architecture

The checked-out source tree contains the app, the packet-tunnel extension, Xcode project/schemes, one Swift package pin,
localization and image assets, entitlements, plists, and license/readme files. The implementation is Swift. The Xcode
project has exactly two native targets in the inspected project file: the `LocalDevVPN` application and `TunnelProv` app
extension. The application embeds `TunnelProv.appex`. Two shared schemes build the app and extension; their `TestAction`
blocks contain no testables, and no test target is declared in the project. [LV-05] [LV-06] [LV-07]

```mermaid
flowchart LR
    User[User or external URL caller] --> App[LocalDevVPN SwiftUI app]
    Shortcut[App Intent shortcuts] --> Manager[TunnelManager]
    App --> Manager
    Manager --> Prefs[NETunnelProviderManager preferences]
    Prefs -->|provider configuration and start options| Ext[TunnelProv NEPacketTunnelProvider]
    Ext --> Flow[NEPacketTunnelFlow read/write]
    Flow --> OS[iOS IP stack and route selection]
    Manager --> Status[NEVPNStatus notifications]
    Status --> App
```

The app owns UI, settings, URL dispatch, preferences, activation requests, status mapping and in-memory logs. The
extension owns tunnel network settings and packet-flow handling. No app-group container, shared database, provider
message handler or custom app-extension IPC was found; the provider reads start options and
`NETunnelProviderProtocol.providerConfiguration`. [LV-01] [LV-03] [LV-04] [LV-06]

## 4. Dependencies, capabilities and entitlements

| Area                      | Source finding                                                                                                                                                                                                                                                                                                                                                   | Status                                                          |
|---------------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|-----------------------------------------------------------------|
| Swift package             | `NavigationBackport` 0.11.5, pinned to `5baf99855f6a0a02022f9b479cc41ad99a8e070c` in `Package.resolved`                                                                                                                                                                                                                                                          | Verified; no resolution was run                                 |
| Platform frameworks       | SwiftUI/Foundation, `NetworkExtension.framework`; `AppIntents` is conditionally imported and the intent is marked available from iOS 16                                                                                                                                                                                                                          | Verified                                                        |
| App entitlement           | `com.apple.developer.networking.vpn.api = allow-vpn` and Network Extension `packet-tunnel-provider`                                                                                                                                                                                                                                                              | Verified in source file                                         |
| Extension entitlement     | Network Extension `packet-tunnel-provider`                                                                                                                                                                                                                                                                                                                       | Verified in source file                                         |
| App groups                | No App Group entitlement or shared-container use found in the inspected tree                                                                                                                                                                                                                                                                                     | Not found                                                       |
| Extension identity        | Principal class is `$(PRODUCT_MODULE_NAME).PacketTunnelProvider`; bundle suffix is `.TunnelProv`; embedded by the app target                                                                                                                                                                                                                                     | Verified                                                        |
| Signing                   | `Build.xcconfig` declares automatic signing, a default development-team value, and an optional local `CodeSigning.xcconfig` include; this is not evidence of a valid signed profile                                                                                                                                                                              | Verified config; profile unverified                             |
| Deployment/platform       | README says iOS 14+. Project-level settings declare iOS 14; target settings also list tvOS platforms/device families and tvOS 17. The app plist requires iPhone OS; the extension plist requires arm64. No build was run, so the tvOS entries do not establish usable Network Extension support there                                                            | Source/config verified; build compatibility unverified          |
| Apple account constraints | This task did not recheck current Apple capability policy or an issued profile. The existing [SideStore audit §17](SIDESTORE.md#17-vpn-and-localdevvpn) records that Network Extensions require paid-team capability availability and that no free-team exception was established; treat that as an account/distribution gate to reconfirm, not as a device test | Existing documentation; account-specific status unverified here |

The separate LocalDevVPN app needs the declared extension entitlements to install and activate its provider. byStore's
documented external interaction is URL opening plus ordinary endpoint/network checks; this source audit identifies no
reason for byStore itself to embed or request a packet-tunnel entitlement. Actual signing, App Store, and OS policy
remain outside this source-only conclusion. [LV-06] [S-01] [B-01]

The active `LICENSE` is titled “StosVPN License” and adds attribution, “based on” disclosure, and same/similar-branding
restrictions to its grant. `LICENSE-old` also exists and contains a different, plain MIT-like text. Do not infer that
the older file supersedes the active root `LICENSE`; applicability and reuse rights need legal review. byStore's
architectural choice is to keep LocalDevVPN external. [LV-07]

## 5. Application lifecycle

`LocalDevVPNApp` presents `ContentView` and dispatches incoming URLs. `TunnelManager` loads all VPN preferences, filters
managers by the extension bundle identifier, maps `NEVPNStatus` to UI state, and observes status notifications. UI
controls start/stop, settings, connection status, and an in-memory log view. `autoConnect` is a user preference and
starts when settings loading completes; it is not a background execution guarantee. [LV-03] [LV-04] [LV-08]

Settings persist interface/peer strings and the intermediate-address option in app `UserDefaults`, validate edits
through `CIDRValidator`, and write interface/peer values into the saved provider configuration. Changing a running
configuration sets a restart flag, stops the current tunnel, then attempts to start again after a disconnected
notification. Temporary App Intent addresses are validated and passed to a start request, not saved as the normal
settings. [LV-02] [LV-04] [LV-09]

No `UIBackgroundModes`, background task, `BGTaskScheduler`, or scene lifecycle reconnection code was found. The app and
operating system may still receive status notifications or enforce on-demand VPN rules; the source cannot establish
timing while suspended or terminated. [LV-03] [LV-04] [LV-06]

## 6. Network Extension implementation

**Verified provider type:** `PacketTunnelProvider` subclasses `NEPacketTunnelProvider`; the extension plist declares
`com.apple.networkextension.packet-tunnel` and names that provider as principal class. [LV-01] [LV-06]

Startup sequence:

1. The app loads or creates a `NETunnelProviderManager`, configures the extension identifier and provider settings,
   saves preferences, reloads, then calls `startVPNTunnel(options:)`. [LV-04]
2. `startTunnel(options:completionHandler:)` prefers per-start options over the saved provider dictionary for the two IP
   keys. It constructs `CIDREndpoint` values, configures IPv4 addresses and routes, calls `setTunnelNetworkSettings`,
   starts the packet loop on success, then calls the completion handler. [LV-01] [LV-02]
3. iOS owns provider process activation and user authorization. Source invokes the Network Extension preference/start
   APIs, but does not implement or prove the OS prompt, approval state, signed-profile acceptance, or provider
   availability. [LV-04] [LV-06]

```mermaid
sequenceDiagram
    participant C as Calling app
    participant L as LocalDevVPN app
    participant M as TunnelManager
    participant I as iOS VPN preferences
    participant P as PacketTunnelProvider
    C ->> L: localdevvpn://enable?scheme=caller
    L ->> M: startVPN()
    M ->> I: load/create, save and reload manager
    M ->> I: startVPNTunnel(options)
    I ->> P: startTunnel(options, completionHandler)
    P ->> I: setTunnelNetworkSettings(IPv4 routes)
    P ->> P: start packetFlow read/write loop
    P -->> I: completionHandler(nil)
    L -->> C: opens caller:// after fixed 1 second
    Note over L, C: Return launch is not a VPN success callback
```

No `stopTunnel`, `handleAppMessage`, `sleep`, `wake`, `cancelTunnelWithError`, or explicit provider cleanup override was
found. Stop requests use `stopVPNTunnel()` through `TunnelManager`. Provider shutdown, packet-read cancellation,
reassertion, and system reconnect are therefore OS/runtime responsibilities in this source. [LV-01] [LV-04] [LV-09]

## 7. VPN configuration and persistence

New configuration uses `NETunnelProviderManager` and `NETunnelProviderProtocol`; the display description is
`LocalDevVPN`, provider bundle ID is app bundle ID plus `.TunnelProv`, and `providerConfiguration` stores
`TunnelIfaceIP` and `TunnelPeerIP`. The manager enables an `NEOnDemandRuleEvaluateConnection` with interface match
`.any`, a connection rule whose `matchDomains` are the configured IP/CIDR strings, `connectIfNeeded`, and on-demand
enabled. `serverAddress` is a display string; the provider source itself notes `tunnelRemoteAddress` is UI-only and does
not route packets. [LV-01] [LV-04]

The source does not establish how iOS interprets those IP/CIDR strings in `matchDomains`, whether the on-demand rule
starts the provider before the app's explicit start call, or whether every saved profile is authorized on a supported
OS. These are **Unverified** platform questions. [LV-04]

On preference load, duplicate configurations for this provider are reduced to one by keeping the first active/connecting
configuration or otherwise the first, then removing the rest. A separate `cleanupAllVPNConfigurations()` function stops
and removes LocalDevVPN profiles, but no call site was found in this checkout. This routine does not remove profiles
belonging to other providers. [LV-04] [LV-09]

The UI validator checks IPv4 syntax, prefix range, route canonicality policy, and identical endpoints. The provider does
not call that validator: `CIDREndpoint` parses a prefix if possible and otherwise falls back to a default prefix; it
does not validate the IP string. Persisted or externally malformed configuration can therefore reach `NEIPv4Settings`
without the UI validation path. Whether the OS rejects such values is unverified. [LV-01] [LV-02] [LV-09]

## 8. IP addressing and routing

| Setting/value | Owner and meaning                                                                                           | Evidence                                   |
|---------------|-------------------------------------------------------------------------------------------------------------|--------------------------------------------|
| `10.7.1.1/32` | LocalDevVPN default tunnel interface address                                                                | LocalDevVPN constant                       |
| `10.7.0.1/32` | LocalDevVPN default peer/destination address and included route                                             | LocalDevVPN constant and provider settings |
| `10.7.0.1`    | SideStore onboarding and AltSideStore reachability fallback; not a separate LocalDevVPN transport or server | Consumer onboarding/readiness code         |
| `utun*`       | Interface name observed by Minimuxer; assigned/managed by iOS, not a literal LocalDevVPN configuration key  | Minimuxer scanner/observer                 |
| TCP `62078`   | Minimuxer's Lockdown default port; not configured, filtered, or hard-coded by LocalDevVPN                   | Minimuxer constants                        |
| TCP `49152`   | Minimuxer's Remote Pairing default port; not configured by LocalDevVPN                                      | Minimuxer constants                        |

The provider sets `NEIPv4Settings` with the selected interface address and subnet mask, an included route for the peer
IP/mask, and `.default()` in `excludedRoutes`. Thus the source configures a destination-specific IPv4 route, not an
all-IPv4 default route. It sets no DNS, IPv6 address/routes, or MTU. A custom peer prefix can widen the included
destination network. [LV-01] [LV-02]

The route is at the IP prefix level and has no source-level port filter: the packet loop handles the routed IP packets
without checking TCP/UDP ports. That makes a TCP probe to a selected service port possible in principle at the same IPv4
peer, but does not establish route delivery, service listening, dynamic-port discovery, or any RSD
behavior. [LV-01] [M-02] [M-05]

Route precedence, handling of local service addresses by the iOS network stack, and behavior when overlapping routes or
other VPNs are installed are not established by this project source. Do not infer that all traffic is tunneled: the
default route is excluded and only the configured peer prefix is included. [LV-01]

## 9. Packet handling and network behavior

`setPackets()` calls `packetFlow.readPackets`. For an `AF_INET` packet with at least 20 bytes, it obtains a mutable byte
pointer and exchanges 32-bit words at indexes 3 and 4, which occupy IPv4 source-address bytes 12–15 and
destination-address bytes 16–19. It then calls `writePackets` for the complete array and recursively registers the next
read. It does not alter TCP/UDP ports, implement a userspace TCP/IP stack, open sockets, forward to a remote host, or
parse Lockdown/RSD. It ignores the `writePackets` Boolean result. Non-IPv4 and short IPv4 packets are also submitted
unchanged; no explicit drop branch is present. [LV-01]

```mermaid
flowchart LR
    App[App opens peer IPv4 address and service port] --> Route[Included peer route]
    Route --> Read[PacketTunnelProvider readPackets]
    Read --> Swap[For IPv4 length >= 20: swap source and destination IP words]
    Swap --> Inject[writePackets back into system packet flow]
    Inject --> Local[Potential local service delivery]
    Local --> Reply[Potential service reply uses reverse path]
    Reply --> Read
    Note[No remote server, socket proxy, port rewrite or protocol authentication in provider] -.-> Read
```

**Inferred intended path:** an app sends to the configured peer IP and service port; the packet enters the tunnel route;
the provider swaps only its IP endpoints and reinjects it, which could present it to a service on the local device. A
response could traverse the same loop in reverse. SideStore describes a local loopback use. **Unverified:** whether the
OS routes those injected packets to the intended local listener and whether TCP handshakes remain valid on each
supported iOS version. There is no source-level listener at the peer address, so do not describe the extension as a
general TCP proxy or remote VPN without additional evidence. [LV-01] [S-01]

The code checks `AF_INET` and a 20-byte minimum but does not validate IPv4 version, header length, total length, or
protocol-specific content before treating bytes as address words. It assumes `protocols` indexes align with `packets`
and uses `assumingMemoryBound(to: UInt32.self)` on packet storage. Alignment, array shape, malformed input, and
packet-flow semantics require runtime/platform testing; no exploitability was established. [LV-01]

## 10. Device-service connectivity model

| Component                          | Responsibility                                                                                                                                               | Not its responsibility                                                                   |
|------------------------------------|--------------------------------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------|
| LocalDevVPN                        | Configure a local IPv4 route and reflect packet IP endpoints through the packet tunnel                                                                       | Pairing, service discovery, Lockdown/RSD protocol, device identity or service operations |
| iOS networking / Network Extension | Select routes and deliver packets through the system-managed packet-flow API                                                                                 | Authentication or application-level readiness                                            |
| Minimuxer                          | Observe interfaces, derive/override peer endpoint, probe the gateway service port, select connection mode, call the chosen gateway and fetch device identity | Creating LocalDevVPN's preferences or proving VPN state solely from `connected`          |
| IDevice                            | Native backend for Lockdown and Remote Pairing service work, using selected endpoint and pairing material                                                    | Creating the external route                                                              |
| libimobiledevice                   | Separate optional backend with its own native protocol/service path                                                                                          | Providing LocalDevVPN's tunnel or proving the IDevice path                               |
| EMProxy                            | Optional in-process WireGuard compatibility/handshake proxy                                                                                                  | Acting as LocalDevVPN or being required for ordinary LocalDevVPN transport               |

Lockdown, AFC, Installation Proxy, Misagent and Remote Pairing are service/protocol layers above IP routing. The
provider neither identifies which service is being contacted nor learns the dynamic service port from Lockdown or RSD.
Minimuxer probes the configured gateway port, can request a protocol-specific port resolution, and updates the gateway
port if its retry succeeds. An IDevice Lockdown `StartService` call returns a service port for its caller; the native
FFI exposes separate Lockdown, AFC, Misagent and Remote Pairing entry points. [LV-01] [M-02] [M-05] [I-01]

Explicit answers:

- **Does LocalDevVPN authenticate the device?** No such logic was found. It reads no pairing records and makes no
  Lockdown/RP calls. [LV-01] [LV-02]
- **Does it communicate directly with Lockdown?** No protocol client or service socket is present in the inspected
  provider/app. It can carry/reflect IP packets that a separate client targets at a Lockdown endpoint, subject to
  unverified OS routing. [LV-01]
- **Does it provide a general-purpose TCP proxy or API consumed by Minimuxer?** No. Minimuxer independently scans routes
  and opens TCP probes; its app-facing API binds a connection configuration, not a LocalDevVPN IPC
  API. [LV-01] [M-01] [M-02] [M-05]
- **Is LocalDevVPN required for both Lockdown and Remote Pairing?** It is one external route for SideStore's `localVPN`
  mode; the same IP route is not protocol-specific. Minimuxer's `remoteServer` mode bypasses the local `utun` gate. The
  source does not prove that LocalDevVPN is mandatory or sufficient for every RP path. [M-03] [M-04]
- **Can it carry dynamic service ports?** The configured IPv4 route is not port-filtered, so different ports at the same
  routed peer can traverse the packet loop in principle. It does not negotiate, discover, or validate those ports;
  dynamic service/RSD connectivity remains unverified. [LV-01] [M-02] [I-01]

## 11. SideStore integration

The pinned official SideStore onboarding has a `LocalDevVPNStep`. It uses `canOpenURL(localdevvpn://)` to infer app
availability, offers the LocalDevVPN App Store link if missing, and opens `localdevvpn://enable?scheme=sidestore` from
“Verify VPN.” `UIApplication.open` success only means the URL launch was accepted; the app then checks on return to
foreground and again after one- and two-second delays. `Set Up Later` bypasses the step. There is no Network Extension
embedded in SideStore's onboarding integration. [S-01] [S-02]

Its `checkStatus()` first accepts **any** scanned interface whose name starts `utun` and whose displayed IP starts
`10.7.`. That branch returns true without a service-port probe. Otherwise it probes
`ConnectionConfig.shared.tunnelPeerIp` or fallback `10.7.0.1` using Minimuxer's TCP test with a 200 ms timeout. The
fallback signal proves only a TCP accept at the configured gateway port, not pairing, expected UDID, TLS, service
identity or successful installation. [S-01] [M-05]

Minimuxer has a stronger later readiness gate: pairing loaded, engine started, optional network requirement,
mode-specific route checks, peer endpoint, TCP probe, then `fetchUDID()`. Installation/profile operations subsequently
need their own authenticated service readiness. A green onboarding check is not equivalent to operational
readiness. [M-03] [M-04] [MINIMUXER.md](MINIMUXER.md)

Settings expose local-VPN versus remote-server mode and peer overrides. The remote-server selection is independent of
LocalDevVPN. Installation and profile refresh both reach Minimuxer/backend operations, but their services differ: app
installation includes transfer/install-service work; profile-only refresh calls Misagent. A tunnel loss can make those
operation sockets fail, but the exact partial-operation consequence is operation-specific and not demonstrated by
LocalDevVPN source. [S-03] [MINIMUXER.md] [IDEVICE.md]

## 12. AltSideStore comparison

| Behavior                                                           | Classification                            | Pinned source result                                                                                                                                                          |
|--------------------------------------------------------------------|-------------------------------------------|-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| URL scheme detection, LocalDevVPN install link, and activation URL | Shared                                    | Both use `localdevvpn://`, `canOpenURL`, and `localdevvpn://enable?scheme=sidestore`                                                                                          |
| Return-to-foreground checks at 0/1/2 seconds                       | Shared                                    | Both recheck after activation returns to the app                                                                                                                              |
| `utun` interface and peer TCP probe                                | AltSideStore-specific improvement         | Alt requires an available `utun`, a pairing-dependent iOS 26.4 `ipsec` condition for non-RP, and a TCP probe to the configured/fallback peer                                  |
| `utun` plus `10.7.*` immediate success branch                      | Official SideStore-specific               | Official onboarding accepts the heuristic before probing the peer                                                                                                             |
| Continue without a working VPN                                     | AltSideStore-specific                     | Alt's step always permits continuing and says to verify later; official SideStore has “Set Up Later” but disables ordinary Continue until its `isConnected` becomes true      |
| Setup diagnostics                                                  | AltSideStore-specific                     | Alt emits a `.localVPN` setup event when readiness changes                                                                                                                    |
| App return scheme                                                  | Confirmed AltSideStore integration defect | The activation URL requests `sidestore`, while pinned AltSideStore `AltStore/Info.plist` registers `bystore`; LocalDevVPN opens exactly the requested scheme after one second |
| LocalDevVPN Bonjour declaration                                    | Unused declaration, not consumer behavior | Its plist lists `_apple-mobdev2._tcp`; no Bonjour browser/publisher call was found in the inspected LocalDevVPN source                                                        |

Alt's route check is stronger than the official immediate `utun + 10.7.*` shortcut, but it remains a reachability
heuristic, not device authentication. Its `SetupReadiness.canReachDevice` falls back to `10.7.0.1`, requires a positive
timeout, and delegates to a TCP-only probe. The byStore copy is therefore useful only as a staged route diagnostic; it
should not mark the device authenticated. [A-01] [A-02] [A-03] [M-05]

The return URL mismatch can leave AltSideStore unopened after LocalDevVPN starts. If the user returns manually, its
foreground observer will run again; that is a recovery possibility, not a functioning callback contract. byStore should
supply `scheme=bystore` and perform its own post-return checks. [LV-03] [A-01] [A-02]

## 13. Minimuxer integration

Minimuxer owns discovery and endpoint state. In `.localVPN` mode, `DeviceConnectionManager` scans interfaces, considers
`utun` entries with IPv4 and no IPv6 addresses, derives peer candidates from route gateway, route destination, and
point-to-point destination, then probes candidates in parallel using the gateway service port. It also probes a
configured override. In `.remoteServer` mode, it probes the configured server endpoint and clears discovered local-VPN
state. [M-02]

`NetworkObserverService` uses an `NWPathMonitor` update stream to refresh endpoint state. If the current mode resolves a
reachable peer, it updates actor `DeviceEndpoint` and notifies the proxy server; otherwise it clears the endpoint and
notifies detached. `isUTunAvailable` means any interface name starts `utun`; the iOS 26.4 `ipsec` check means any
`ipsec` interface. Neither predicate identifies the LocalDevVPN provider. [M-03]

`MinimuxerImpl.isReady` requires a loaded pairing file and started state, optionally requires a satisfied Wi-Fi path,
and handles connection mode. `.localVPN` checks `utun` and on iOS 26.4+ asks for `ipsec` for non-RP pairing. Then it
resolves the endpoint, probes TCP at the gateway service port, and fetches UDID through the gateway. `.remoteServer`
skips the `utun` check but still needs endpoint and device checks. `testTCP` only establishes a TCP connection to the
selected port. [M-04] [M-05] [M-06]

```mermaid
flowchart LR
    VPN[External LocalDevVPN or other route] --> OS[OS interface and route table]
    OS --> Scan[Minimuxer scanner and observer]
    Scan --> Peer[Derived or user override peer IP]
    Peer --> Probe[TCP probe at selected gateway service port]
    Probe --> Identity[Gateway fetchUDID / live device check]
    Identity --> Services[Authenticated service operations]
    Alt[remoteServer mode] --> Probe
    URL[SideStore activation URL] --> VPN
    Note[URL launch and VPN connected state are not readiness proof] -.-> Identity
```

| Condition                                         | Source-supported response                                                                                                  | Remaining uncertainty                                                                      |
|---------------------------------------------------|----------------------------------------------------------------------------------------------------------------------------|--------------------------------------------------------------------------------------------|
| LocalDevVPN not installed                         | `canOpenURL` can report unavailable; onboarding offers a store link; operation readiness fails if no usable route/endpoint | URL scheme query result can be stale or affected by platform privacy/registration behavior |
| Installed but disabled                            | No matching route/peer should pass the stronger Minimuxer check; SideStore can request activation                          | On-demand rule and iOS status may cause activation without an explicit UI action           |
| OS reports connected, route wrong                 | A status-only check can be positive; Minimuxer endpoint/TCP/identity steps can fail                                        | Specific route selection requires device observation                                       |
| Interface exists but peer unreachable             | Minimuxer fails its TCP probe and does not claim reachable endpoint                                                        | Exact failure class depends on route/socket evidence                                       |
| TCP port accepts but pairing/authentication fails | Onboarding may be positive; `fetchUDID`/gateway or later service operation can fail                                        | Device/native phase and error need instrumentation                                         |
| Tunnel drops during install or profile refresh    | Path observer can rescan and clear/update endpoint; an established native socket may fail                                  | Whether a given operation is safely resumable depends on the operation's mutation boundary |
| Device/network changes                            | NWPathMonitor and interface scan can refresh route and endpoint                                                            | Background execution timing and endpoint stability are runtime matters                     |
| Tunnel restarts while native session is open      | The old TCP/session may be invalidated; later native call may return a socket/session error                                | No LocalDevVPN-aware session handoff or guaranteed native reconnect is established         |

The integration requirement is endpoint-and-session validation. A route event should invalidate cached readiness; a new
operation should establish current endpoint and device identity. Do not treat the USBMux metadata proxy as forwarding
arbitrary service TCP streams; its role is documented separately
in [Minimuxer §12](MINIMUXER.md#12-usbmuxd-metadata-proxy-behavior)
and [libimobiledevice §8](LIBIMOBILEDEVICE.md#8-transport-architecture).

## 14. IDevice and libimobiledevice boundaries

The route does not choose a native backend. IDevice's FFI exposes a Lockdown connection, pairing-backed session start,
service start with returned port/SSL metadata, and separate AFC/Misagent/RP functions. Those are protocol and operation
responsibilities above the route. SideStore's pinned Minimuxer integration uses its selected gateway and direct TCP
provider path; for the byStore rewrite, IDevice remains the initial preferred backend under the task's architecture
decision. [I-01] [M-04] [MINIMUXER.md](MINIMUXER.md)

libimobiledevice is a distinct optional implementation with its own transport and service behavior. The existing
artifact audit describes direct TCP to the advertised endpoint and separates device/pair-record metadata from the
service stream. No LocalDevVPN-specific capability gap was demonstrated that would justify adding this backend to the
minimal byStore design. Do not merge its pairing, TLS or service assumptions with
IDevice. [B-01] [LIBIMOBILEDEVICE.md](LIBIMOBILEDEVICE.md)

The classic Lockdown `62078` constant belongs to Minimuxer/IDevice integration. Lockdown `StartService` and RSD
service-port negotiation belong to the backend/protocol layer. The packet tunnel's IP route is blind to those protocols
and ports. LocalDevVPN neither authenticates pairing records nor proves that a backend's TLS/session checks
succeeded. [LV-01] [M-05] [I-01] [B-01]

## 15. EMProxy relationship

EMProxy is a separate optional, in-process Minimuxer proxy used for a WireGuard compatibility path. The SideStore boot
manager starts it **before** Minimuxer only when `enableEMPforWireguard` is enabled. Its wrapper binds connection
configuration and sets a handshake peer/Lockdown port before starting the EMProxy listener. Background refresh has a
corresponding optional start call. The boot method does not query LocalDevVPN; the onboarding route check is a separate
UI step, so the source does not make EMProxy wait for VPN readiness. This is not LocalDevVPN, is not launched by the
LocalDevVPN app, and is not a prerequisite in LocalDevVPN's source. [S-04] [E-01] [M-07]

At the contract level the two can be enabled independently; EMProxy may use the configured/observed peer as a handshake
endpoint, but the source does not make it a dependency of the packet-tunnel app. Ordinary Lockdown/RP service operations
use their selected gateway; EMProxy is required only for the configured WireGuard compatibility route, not for every
LocalDevVPN operation. Deeper EMProxy protocol and security analysis is outside this audit; see the
pinned [Minimuxer EMProxy section](MINIMUXER.md#11-vpn-and-transport-architecture) and defer a separate component audit
if that path is adopted.

## 16. URL schemes and external control interface

| URL                                     | Behavior in LocalDevVPN                                                                 |
|-----------------------------------------|-----------------------------------------------------------------------------------------|
| `localdevvpn://`                        | Used by consumers to test whether the scheme can be opened; no action for an empty host |
| `localdevvpn://enable?scheme=<scheme>`  | Calls `startVPN()`, then after a fixed one-second delay tries to open `<scheme>://`     |
| `localdevvpn://disable?scheme=<scheme>` | Calls `stopVPN()`, then after a fixed one-second delay tries to open `<scheme>://`      |
| Other host                              | No action                                                                               |

The implementation checks the `localdevvpn` scheme and host `enable`/`disable`; it does not allowlist the callback
scheme, validate a caller identity, return status data, wait for tunnel activation, or expose a readiness callback.
`UIApplication.open` is a launch request. The completion-handler overload is used by SideStore only to report a failed
URL launch; it is not the tunnel's completion result. `URL(string:)!` is used for the derived
callback. [LV-03] [S-01] [A-01]

Both current consumers pass `scheme=sidestore`. Official SideStore registers `sidestore`; AltSideStore registers
`bystore` only and queries `localdevvpn`. LocalDevVPN returns to the scheme supplied by the caller, so the Alt mismatch
is source-confirmed. [S-02] [A-02]

## 17. VPN readiness and failure scenarios

Use the following distinct evidence ladder:

1. **Provider available:** `canOpenURL(localdevvpn://)` succeeds. This is app-scheme availability only.
2. **Activation requested:** `UIApplication.open` accepts the enable URL. This is a launch event only.
3. **Tunnel status:** LocalDevVPN or iOS reports `.connected`. This is not device routing proof.
4. **Route/interface observed:** Minimuxer sees a candidate tunnel and obtains a peer address. Interface presence alone
   is not endpoint proof.
5. **Endpoint TCP reachable:** a TCP connect to the protocol's configured service port succeeds. This is not
   pairing/authentication proof.
6. **Device identity verified:** backend returns a live UDID matching the expected local device. This is stronger than a
   cached identifier.
7. **Service authenticated and ready:** the selected protocol session and specific operation service succeeds.

Official SideStore onboarding can jump from step 3-ish heuristic to a green UI at `utun + 10.7.*`; AltSideStore requires
an interface and TCP endpoint; Minimuxer adds `fetchUDID`; operation preflight adds the service semantics. No single
“VPN connected” status covers all stages. [S-01] [A-03] [M-03] [M-04]

The following state graph is a **proposed byStore readiness model**, not existing LocalDevVPN behavior:

```mermaid
stateDiagram-v2
    [*] --> ProviderCheck
    ProviderCheck --> ProviderUnavailable: scheme unavailable
    ProviderCheck --> ActivationRequired: provider available
    ActivationRequired --> ActivationRequested: user opens enable URL
    ActivationRequested --> TunnelReported: app returns / status observed
    ActivationRequested --> ActivationRequired: launch or activation failed
    TunnelReported --> RouteObserved: candidate interface and route found
    TunnelReported --> ActivationRequired: disconnected or wrong interface
    RouteObserved --> EndpointReachable: selected TCP endpoint accepts
    RouteObserved --> ActivationRequired: no usable peer route
    EndpointReachable --> IdentityVerified: authenticated live UDID matches
    EndpointReachable --> PairingOrSessionFailure: identity/authentication fails
    IdentityVerified --> ServiceReady: required service succeeds
    IdentityVerified --> ServiceFailure: service check fails
    ServiceFailure --> RouteObserved: route remains valid; retry preflight
    PairingOrSessionFailure --> ActivationRequired: preserve pairing; diagnose
    ServiceReady --> [*]
```

## 18. Security and privacy findings

| ID / severity                            | Confidence and reachability                                                                                                                                | Trigger and actual behavior                                                                                                                                                              | Potential consequence                                                                                                                                                        | Mitigation and required validation                                                                                                                                                   |
|------------------------------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| LV-S1 / **P2**, input-control boundary   | High source confidence; external URL is reachable whenever the app is installed and its scheme can be invoked. OS authorization/confirmation is unverified | A caller can request `enable`/`disable`; the app does not authenticate the caller. The optional callback scheme is caller-controlled and force-unwrapped into a URL                      | Unwanted VPN state change if OS accepts an already-authorized start; arbitrary app-scheme launch; malformed callback may trap. No exploit or OS prompt behavior demonstrated | Restrict commands/callback schemes, avoid force unwrap, require user intent for state changes. On-device test authorization prompts, URL return and malformed inputs                 |
| LV-S2 / **P2**, reliability/privacy      | High source confidence; reached through normal SideStore activation when another VPN is connected/connecting                                               | `getActiveVPNManager` chooses any active manager; `startVPN` stops it, then starts LocalDevVPN after a disconnected notification. LocalDevVPN excludes the default route                 | A different full-tunnel or privacy route can be interrupted; user traffic may temporarily follow a different route. Actual leak/traffic outcome is unverified                | Detect and disclose the existing provider; avoid silent stop or require confirmation. Test route transitions on a device                                                             |
| LV-S3 / **P2**, readiness defect         | High source confidence; current official SideStore onboarding path                                                                                         | Official onboarding marks connected if any `utun` interface has a `10.7.*` IP, without checking the selected peer or authenticating the device                                           | False-positive onboarding and later install/refresh failure                                                                                                                  | Require staged endpoint, live identity and operation-service checks; test unrelated tunnel and TCP-only acceptor cases                                                               |
| LV-S4 / **P2**, integration defect       | High source confidence; AltSideStore consumer only                                                                                                         | Alt requests callback `sidestore`, but declares only `bystore`                                                                                                                           | Return-to-app callback can fail; user must manually return before Alt's foreground checks run                                                                                | Use `scheme=bystore`; validate both activation and return on device                                                                                                                  |
| LV-S5 / **P3**, packet robustness        | High confidence for code shape; impact/runtime reachability unverified                                                                                     | Packet handler has shallow IPv4 validation, pointer-alignment assumption, no array-length guard for `protocols[i]`, ignored `writePackets` result, and no explicit provider stop cleanup | Malformed/unusual packet handling or extension shutdown can be brittle or opaque; no memory-safety exploit is established                                                    | Validate headers and array bounds, handle write failure, implement/verify lifecycle cancellation as appropriate. Exercise malformed and shutdown cases in a safe test harness/device |
| LV-S6 / **P3**, configuration robustness | High source confidence; requires stale or malformed persisted data                                                                                         | UI and App Intent validate addresses, but `startTunnel` calls permissive `CIDREndpoint` directly                                                                                         | Invalid saved IP/prefix can be passed to Network Extension and fail activation or configure unexpected masks                                                                 | Validate at the provider boundary and propagate a clear error. Test invalid saved configuration and provider rejection                                                               |

No P0/P1 finding was confirmed. **Not found** in the inspected Swift/extension/project tree: Apple credentials, keychain
use, pairing-record access, signing private keys, a network listener, a socket client, `URLSession`, external telemetry,
app-group storage, or protocol calls to Lockdown/AFC/Misagent/RSD. The app has a Bonjour-service plist declaration, but
no Bonjour browser/publisher call was found. DEBUG logs print tunnel option/config values; app logs are an in-memory
array, and the provider's public `os_log` is compiled only under `DEBUG`. These findings bound the inspected code; they
do not prove all OS/app-store behavior or source outside this checkout. [LV-01] [LV-03] [LV-04] [LV-06] [LV-08]

## 19. Concurrency, lifecycle and cleanup

Preference loads/saves and `startVPNTunnel` are asynchronous callbacks. There is no global start-request actor/lock in
the inspected `TunnelManager`; duplicate configuration cleanup exists, but it is not a guarantee that concurrent starts
are serialized. `isProcessingStatusChange` protects only the status-change duplicate-cleanup path. A stop request uses
the cached manager and returns without reloading preferences when that value is nil, so an early URL disable racing
initial preference loading may not stop a persisted connection. These are source-based reliability risks; scheduling and
user impact require runtime validation. [LV-04] [LV-09]

The one-second callback is independent of the asynchronous start/stop result. The App Intent returns `.result()` after
it calls the synchronous `startVPN`/`stopVPN` request methods; it does not wait for a connected/disconnected status or a
reachable device. `autoConnect` and on-demand settings express start mechanisms, but source does not prove automatic
recovery after process death, route loss, reboot, or all network changes. [LV-03] [LV-04] [LV-09]

For a tunnel loss during a device operation, the network observer may clear/recompute the endpoint. An already-open
native socket/session still needs backend-specific error handling; LocalDevVPN does not notify or reauthenticate IDevice
sessions. Treat an interrupted install as potentially having an uncertain operation outcome and avoid blind replay until
the backend reports the mutation boundary. [M-03] [M-04] [IDEVICE.md]

## 20. Historical BrokenPipe investigation

The reported `Lockdown session failed: Socket(Os { code: 32, kind: BrokenPipe, message: "Broken pipe" })` was traced in
the existing audits to the IDevice Lockdown session path. It is consistent with a write to an unusable socket, but it
does not identify which peer closed, the exact protocol phase, or the route as the cause. The local packet-tunnel source
adds a testable route/lifecycle hypothesis, not causal evidence. Do not attribute the error to LocalDevVPN or claim a
VPN setting fixes it. See [IDevice §19](IDEVICE.md#19-brokenpipe-end-to-end-investigation-and-decision-tree)
and [Minimuxer §19](MINIMUXER.md#19-brokenpipe-diagnostic-investigation). [I-01] [M-04]

| Failure category            | Observable signal                                                           | Likely boundary                                               | Evidence needed to distinguish                                                          |
|-----------------------------|-----------------------------------------------------------------------------|---------------------------------------------------------------|-----------------------------------------------------------------------------------------|
| Route unavailable           | No candidate endpoint, timeout, or local routing error                      | OS route / LocalDevVPN packet delivery / endpoint discovery   | Timestamped interfaces/routes, selected address, socket errno, tunnel status            |
| TCP connection refused      | Immediate connect/poll error                                                | Target address/port has no accepting service or active reject | Raw errno, numeric endpoint/port, route and packet observation                          |
| TCP connection reset        | Reset during connect or established stream                                  | Peer, OS, or intermediate path closes/reset stream            | TCP trace and timing, endpoint generation, device service logs                          |
| TCP closes during handshake | EOF, short/missing plist response, or socket write failure                  | Lockdown/RSD protocol phase or route interruption             | Request/response phase, byte counts, native status, packet timing                       |
| Pairing rejection           | Explicit Lockdown/RP trust or pairing error                                 | Pairing/session protocol                                      | Selected record type, response, expected UDID and non-destructive trust evidence        |
| TLS/session failure         | TLS upgrade/handshake error or StartSession response lacking expected state | Native TLS/session layer                                      | Session response, TLS alert/phase, exact backend artifact/configuration                 |
| Native gateway failure      | Backend-specific FFI, handle, timeout or service error                      | IDevice/libimobiledevice adapter or service implementation    | Raw native code, operation/session ID, ownership and backend selection                  |
| VPN lifecycle interruption  | Status/path/interface generation changes near socket failure                | Network Extension/system route and open native session        | Status notifications, NWPath/interface timeline, old/new endpoint and socket close time |

These categories can overlap. A TCP success before a later BrokenPipe only proves the earlier probe connected to a TCP
port. Preserve raw backend error, protocol, operation, endpoint and route generation before presenting a
remediation. [M-04] [I-01]

This recovery flow is a **conceptual byStore diagnostic plan**; the source confirms only the observations and boundaries
named in the left column, not these future transitions:

```mermaid
flowchart TD
    Start[Capture operation, endpoint, protocol, route generation and raw error] --> Classify{Observed boundary}
    Classify -->|No interface or route| Route[Rescan route; ask user to activate external VPN if needed]
Classify -->|TCP timeout/refused/reset|TCP[Retest selected address and service port; preserve errno]
Classify -->|Pairing or TLS/session rejection|Auth[Preserve pairing data; record protocol phase; do not reset automatically]
Classify -->|Native gateway/service error| Native[Keep backend code, operation ID and service name]
Classify -->|VPN/path changed|Loss[Invalidate endpoint and open session generation]
Route --> Preflight[Recheck route, TCP endpoint, live UDID and required service]
TCP --> Preflight
Auth --> Preflight
Native --> Preflight
Loss --> Outcome{Mutation outcome known?}
Outcome -->|No|Reconcile[Reconcile device state before offering retry]
Outcome -->|Yes|Preflight
Reconcile --> Preflight
Preflight --> Ready[Resume only after explicit operation preflight succeeds]
```

## 21. Minimal byStore integration recommendation

Keep LocalDevVPN separately installed and user-controlled. byStore should open its documented external URI and verify
each state itself; it should not contain a Network Extension target, copy this provider, or treat the VPN app as an
authenticated device backend. Keep IDevice as the initial backend. Do not add libimobiledevice without a concrete
capability gap. Keep Lockdown and Remote Pairing pairing material distinct from VPN
settings. [LV-06] [B-01] [IDEVICE.md]

Recommended sequence:

1. **Availability:** query `localdevvpn` using `canOpenURL` with the scheme listed in `LSApplicationQueriesSchemes`;
   report unavailable clearly.
2. **User-guided activation:** open `localdevvpn://enable?scheme=bystore` only from an explicit user action. Treat
   URL-open completion as launch result only.
3. **Return check:** when byStore becomes active, re-read tunnel/interface state; do not rely on the one-second return
   delay.
4. **Route detection:** use one route/interface observer, preferably the selected device-connection layer's current
   scan; identify the candidate and address rather than any `utun` alone.
5. **Endpoint reachability:** run a bounded TCP probe at the selected protocol's actual service endpoint/port; keep
   refused, reset and timeout distinct.
6. **Live identity:** perform an authenticated IDevice operation and compare the live UDID with the expected device. A
   cached UDID is not a live connection proof.
7. **Authenticated service readiness:** verify the precise service needed by the operation (Lockdown, AFC/Installation
   Proxy, Misagent, or RP/RSD path).
8. **Operation preflight:** installation and profile-only refresh have different services and mutation boundaries;
   preflight the specific workflow.
9. **Connection loss:** invalidate endpoint/session generation, stop or fail the current operation at a safe boundary,
   recheck route and identity, then offer an explicit retry only when outcome is known.
10. **Diagnostics:** record redacted state transitions, selected endpoint/port, protocol, operation ID, status changes
    and raw error phase; never log credentials, pairing data, tokens or private keys.

Suggested Swift-facing abstraction (conceptual only; not implemented):

```swift
enum RouteReadiness {
    case providerUnavailable
    case activationRequired
    case interfaceMissing
    case endpointUnavailable(address: String?)
    case tcpReachable(address: String, port: UInt16)
    case deviceIdentityVerified(udid: String)
    case serviceReady(name: String)
    case interrupted(reason: String)
}

protocol ExternalDeviceRoute {
    func requestActivation(returnScheme: String) async -> Bool
    func inspectRoute() async -> RouteReadiness
    func verifyDeviceIdentity() async throws -> String
    func verifyService(_ service: DeviceService) async throws
}
```

This is a proposed byStore boundary, not a LocalDevVPN API. Implement one owner for network observation and derive the
UI from those transitions. A `remoteServer` mode can remain separate if deliberately supported; do not present it as
LocalDevVPN readiness. [M-01] [M-02] [M-03] [M-04]

## 22. Runtime validation matrix

All rows are **NOT EXECUTED**. Tests require an authorized physical device and user-controlled tunnel approval. No
credentials, pairing records, VPN state or device were accessed in this audit.

| Priority / test                                    | Preconditions                                                                                          | Action                                                                                         | Expected observable result                                                                   | Failure evidence to collect                                                          | Acceptance criterion                                                                              |
|----------------------------------------------------|--------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------|----------------------------------------------------------------------------------------------|--------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------|
| P0 fresh install and authorization                 | Supported iOS device; valid signed LocalDevVPN build/profile; byStore installed                        | Install, open, request first tunnel activation                                                 | OS authorization is clear; provider starts only after approval; status changes correlate     | OS prompt, preference-save/start errors, provider logs, status timestamps            | Approved install creates one profile and reaches connected without unexplained duplicate profiles |
| P0 first and repeated activation                   | First activation completed                                                                             | Enable, disable, enable repeatedly from app and external URI                                   | One intended manager; callbacks return to byStore; current state is shown                    | URI-open result, provider status, duplicate profiles, timing                         | Each request yields a truthful current state; no stale or duplicate tunnel                        |
| P0 route and interface                             | Tunnel active; approved test device/service                                                            | Inspect interface, addresses, included/excluded routes and selected peer                       | Only intended peer prefix routes through tunnel; default route remains excluded              | OS route/interface dump, interface addresses, route table, packet timestamps         | Observed route matches configured prefix and no unintended default-route change                   |
| P0 TCP Lockdown                                    | Correct endpoint, Lockdown port, pairing record available                                              | Probe TCP, then open a Lockdown connection                                                     | TCP reachability and authenticated Lockdown session are reported separately                  | errno, connect timing, QueryType/StartSession/TLS phase                              | Correct live device identity is returned through the expected route                               |
| P0 authenticated UDID                              | Pairing material already imported and expected device known                                            | Fetch UDID live over IDevice                                                                   | Live identity matches the selected device                                                    | Backend/raw error, endpoint, pairing protocol, expected/returned identity (redacted) | No cached-only result satisfies the live identity gate                                            |
| P0 service operation split                         | Device identity verified; signing state available only where install needs it                          | Test AFC transfer, Installation Proxy install and Misagent profile refresh separately          | Each operation reaches only its required service and reports its own result                  | Service names/ports, native result, transfer/install/profile mutation result         | No success unless the specific service operation confirms completion                              |
| P0 Remote Pairing and dynamic ports                | Supported RP-capable device/OS and authorized RP pairing record                                        | Discover RP endpoint/port, establish RP/RSD, connect to a negotiated service port              | Route can carry the negotiated path without assuming Lockdown 62078                          | Discovery result, port, IPv4/IPv6 path, tunnel and service errors                    | Correct authenticated device/service response on negotiated port; no port hard-code assumption    |
| P1 app background/foreground                       | Tunnel active and byStore on onboarding/diagnostics screen                                             | Background and restore each app during activation and an idle route                            | State is recomputed when active; no false readiness from stale UI                            | App lifecycle times, status notification, interface/peer and probe results           | UI reflects current route/identity after resume                                                   |
| P1 device reboot and reconnect                     | Approved persistent configuration                                                                      | Reboot device; reopen apps; observe configured on-demand behavior                              | User-visible state matches actual provider and route; reconnection behavior is documented    | Profile status, authorization, provider logs, route timeline                         | Recovery is deterministic or explicit user action is requested                                    |
| P1 network change                                  | Active tunnel and connected device; controlled Wi-Fi/cellular transition                               | Change network, return, observe route and endpoint refresh                                     | Old endpoint is invalidated; new endpoint is re-probed                                       | NWPath/interface events, endpoint generations, socket failures                       | No operation uses stale reachability as readiness                                                 |
| P1 repeated toggle/start-stop race                 | No mutation operation running                                                                          | Issue rapid but bounded start/stop requests and cold-launch disable                            | Requests serialize or expose conflict without stale `connected` state                        | API errors, preference callbacks, status notifications, manager list                 | One final profile/state; no unhandled crash or false success                                      |
| P1 mid-operation tunnel loss                       | A reversible/read-only service operation; then separately a controlled install test only if authorized | Disconnect route during the operation                                                          | Operation reports interruption and whether mutation outcome is known                         | Native phase, partial bytes, service response, status/path timeline                  | No blind retry when mutation outcome is uncertain; safe recovery is explicit                      |
| P1 recovery after an error                         | Known non-mutating failure with route restored; user-approved device                                   | Correct the route/endpoint or wait for reconnect, then explicitly rerun readiness and one read | UI distinguishes recovered route from a recovered authenticated session                      | Original and retry errors, endpoint generation, live UDID and operation ID           | No stale session or cached identity reports success after recovery                                |
| P1 callback and input handling                     | Installed apps with `bystore` scheme; test build; user consent                                         | Call enable/disable with supported, empty and malformed callback values                        | Invalid values fail safely; successful return targets the registered caller                  | Crash report, open result, VPN status and prompt                                     | No force-unwrapped callback crash; state change is user-intent aligned                            |
| P2 concurrent device operations                    | Authenticated device and independent read-only service calls                                           | Run bounded concurrent device reads while route remains stable                                 | Backend serialization/parallelism is observable and all results map to correct operation IDs | Session handles, operation IDs, endpoint generation and native errors                | No cross-operation response mix-up or stale endpoint use                                          |
| P2 unrelated tunnel false positive                 | Separate tunnel with `utun`/10.7 address or test interface                                             | Run official/Alt readiness screens with peer unreachable                                       | Onboarding does not report authenticated readiness                                           | Interface/IP heuristic, TCP probe result, actual identity check                      | Only authenticated-device evidence passes the readiness state                                     |
| P2 tunnel restart with open native session         | Safe non-mutating session                                                                              | Restart LocalDevVPN while session is open; perform one read                                    | Old session is invalidated or explicitly re-established                                      | Session/socket result, route generation, endpoint timestamp                          | No stale session is reused as healthy after route generation changes                              |
| P2 provider shutdown and malformed packet behavior | Safe test fixture and device logging; no production device mutation                                    | Exercise repeated stop, provider termination, short/malformed IPv4 and IPv6 traffic            | Extension stops cleanly; packet outcome and error are observable                             | Extension termination, write result, crash log, packet counters                      | No crash/hang; unsupported traffic is explicitly characterized                                    |

## 23. Open questions and blockers

1. Does the OS deliver the reflected packets to the intended device-local service for every supported iOS/device
   configuration?
2. Which listeners accept the configured interface/peer mapping, and are both Lockdown and RP/RSD service paths
   reachable through it?
3. Do on-demand `matchDomains` values containing IP/CIDR strings behave as intended on target OS versions?
4. Does the LocalDevVPN packet tunnel satisfy Minimuxer's iOS 26.4 `ipsec` requirement for non-RP Lockdown? Source
   inspection cannot answer this.
5. Which signing teams/profiles and distribution channels can install this separately signed Network Extension app?
6. What happens to a read/write packet loop on system stop, extension crash, sleep, reboot and reassertion?
7. Can IPv6 or dynamically negotiated RSD/service endpoints be used, and if so what route/interface requirements apply?
8. Should LocalDevVPN's URL command require confirmation and should it allow arbitrary callback schemes?
9. The active custom license and legacy `LICENSE-old` conflict in appearance; legal applicability should be confirmed
   before any reuse or redistribution.

These are validation questions, not source-proven defects beyond the findings in §18. Physical-device work and current
platform/account confirmation are required before claiming broad support.

## 24. Source reference index

Evidence labels used above map to the following exact repository pins. Line ranges are one-based source lines. The
private/local `AltSideStore` source is also available at `ref/AltSideStore` in this audit checkout.

### LocalDevVPN — `af3fd697803ada4ac2b8d518358f5ab0a534844c`

- **LV-01:** [
  `TunnelProv/PacketTunnelProvider.swift`, provider startup and packet loop, lines 21–98](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/TunnelProv/PacketTunnelProvider.swift#L21-L98)
- **LV-02:** [
  `LocalDevVPN/Constants.swift`, defaults, lines 11–18](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LocalDevVPN/Constants.swift#L11-L18); [
  `TunnelProv/CIDRValidator.swift`, endpoint model, lines 21–70](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/TunnelProv/CIDRValidator.swift#L21-L70); [parser/pair validation, lines 151–290](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/TunnelProv/CIDRValidator.swift#L151-L290)
- **LV-03:** [
  `LocalDevVPN/LocalDevVPNApp.swift`, URL dispatch, lines 10–48](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LocalDevVPN/LocalDevVPNApp.swift#L10-L48); [
  `LocalDevVPN/Info.plist`, URL and Bonjour declarations, lines 21–44](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LocalDevVPN/Info.plist#L21-L44)
- **LV-04:** [
  `LocalDevVPN/ContentView.swift`, persisted provider configuration, lines 80–92](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LocalDevVPN/ContentView.swift#L80-L92); [manager creation/on-demand settings, lines 265–329](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LocalDevVPN/ContentView.swift#L265-L329)
- **LV-05:** [
  `LocalDevVPN.xcodeproj/project.pbxproj`, app and extension targets, lines 139–187](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LocalDevVPN.xcodeproj/project.pbxproj#L139-L187); [
  `LocalDevVPN.xcscheme`, app/TestAction, lines 5–33](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LocalDevVPN.xcodeproj/xcshareddata/xcschemes/LocalDevVPN.xcscheme#L5-L33); [
  `TunnelProv.xcscheme`, extension/TestAction, lines 6–47](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LocalDevVPN.xcodeproj/xcshareddata/xcschemes/TunnelProv.xcscheme#L6-L47)
- **LV-06:** [
  `LocalDevVPN/LocalDevVPN.entitlements`, lines 1–14](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LocalDevVPN/LocalDevVPN.entitlements#L1-L14); [
  `TunnelProv/TunnelProv.entitlements`, lines 1–10](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/TunnelProv/TunnelProv.entitlements#L1-L10); [
  `TunnelProv/Info.plist`, extension point/principal class, lines 23–35](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/TunnelProv/Info.plist#L23-L35)
- **LV-07:** [
  `LocalDevVPN.xcodeproj/project.pbxproj`, build settings, lines 310–528](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LocalDevVPN.xcodeproj/project.pbxproj#L310-L528); [package reference, lines 565–579](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LocalDevVPN.xcodeproj/project.pbxproj#L565-L579); [
  `Build.xcconfig`, signing and bundle defaults, lines 4–24](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/Build.xcconfig#L4-L24); [
  `Package.resolved`, NavigationBackport pin, lines 1–15](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LocalDevVPN.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved#L1-L15); [
  `README.md`, project claims and minimum iOS, lines 13–27](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/README.md#L13-L27); [
  `LICENSE`, active terms, lines 1–34](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LICENSE#L1-L34); [
  `LICENSE-old`, legacy MIT text, lines 1–21](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LICENSE-old#L1-L21)
- **LV-08:** [
  `LocalDevVPN/ContentView.swift`, in-memory logger, lines 19–36](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LocalDevVPN/ContentView.swift#L19-L36); [log view, lines 1542–1552](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LocalDevVPN/ContentView.swift#L1542-L1552)
- **LV-09:** [
  `LocalDevVPN/ContentView.swift`, status mapping, lines 219–263](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LocalDevVPN/ContentView.swift#L219-L263); [active status and start request, lines 362–450](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LocalDevVPN/ContentView.swift#L362-L450); [start/stop/restart/status/cleanup, lines 452–744](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LocalDevVPN/ContentView.swift#L452-L744); [auto-connect check, lines 816–819](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LocalDevVPN/ContentView.swift#L816-L819); [settings validation/save, lines 1417–1469](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LocalDevVPN/ContentView.swift#L1417-L1469); [
  `LocalDevVPN/VPNShortcuts.swift`, App Intent, lines 10–135](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LocalDevVPN/VPNShortcuts.swift#L10-L135)

### SideStore — `cd260851ae99bf1fc946b123db24e89c8cd21dc6`

- **S-01:** [
  `SideStore/Views/Onboarding/OnboardingView.swift`, LocalDevVPN onboarding, lines 326–525](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Onboarding/OnboardingView.swift#L326-L525)
- **S-02:** [`AltStore/Info.plist`, `sidestore` registration and
  `localdevvpn` query permission, lines 51–84](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Info.plist#L51-L84)
- **S-03:** [
  `SideStore/Views/Settings/Advanced/Connection/ConnectionConfig.swift`, local VPN/remote server state, lines 25–71](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Connection/ConnectionConfig.swift#L25-L71)
- **S-04:** [
  `SideStore/AppBootManager.swift`, optional EMProxy-before-Minimuxer order, lines 33–59](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/AppBootManager.swift#L33-L59); [
  `SideStore/Core/DeviceApi/EMProxyWrapper.swift`, optional wrapper, lines 12–57](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/EMProxyWrapper.swift#L12-L57); [
  `SideStore/Core/Operations/StandaloneOperations/BackgroundRefreshAppsOperation.swift`, optional background start, lines 67–69](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/BackgroundRefreshAppsOperation.swift#L67-L69)

### AltSideStore — `b71105e804ee3184ed840be27d7664a327cb989e`

- **A-01:** [
  `SideStore/Views/Onboarding/OnboardingView.swift`, route check, return URL and continue flow, lines 309–512](https://github.com/buburod/AltSideStore/blob/b71105e804ee3184ed840be27d7664a327cb989e/SideStore/Views/Onboarding/OnboardingView.swift#L309-L512)
- **A-02:** [`AltStore/Info.plist`, `bystore` registration and
  `localdevvpn` query permission, lines 51–86](https://github.com/buburod/AltSideStore/blob/b71105e804ee3184ed840be27d7664a327cb989e/AltStore/Info.plist#L51-L86)
- **A-03:** [
  `SideStore/Core/Auth/SetupReadiness.swift`, configured/fallback endpoint TCP helper, lines 34–44](https://github.com/buburod/AltSideStore/blob/b71105e804ee3184ed840be27d7664a327cb989e/SideStore/Core/Auth/SetupReadiness.swift#L34-L44)

### Minimuxer — `12be70dc2627307a16bfd2dc7a009080d5bec909`

- **M-01:** [
  `Sources/MinimuxerApi.swift`, modes, service port and config binding, lines 27–89](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerApi.swift#L27-L89)
- **M-02:** [
  `Sources/Services/DeviceConnectionManager.swift`, TCP resolution and mode-specific refresh, lines 66–196](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/DeviceConnectionManager.swift#L66-L196); [tunnel and peer candidate selection, lines 206–282](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/DeviceConnectionManager.swift#L206-L282)
- **M-03:** [
  `Sources/Services/NetworkObserverService.swift`, path/endpoint observation, lines 48–165](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/NetworkObserverService.swift#L48-L165); [interface predicates, lines 215–235](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/NetworkObserverService.swift#L215-L235)
- **M-04:** [
  `Sources/MinimuxerImpl.swift`, readiness sequence, lines 105–205](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerImpl.swift#L105-L205); [
  `fetchUDID`, lines 415–418](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerImpl.swift#L415-L418)
- **M-05:** [
  `Common/NetworkUtils.swift`, TCP-only probe, lines 11–107](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/NetworkUtils.swift#L11-L107); [
  `Common/MinimuxerConstants.swift`, default ports, lines 11–27](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/MinimuxerConstants.swift#L11-L27)
- **M-06:** [
  `Sources/Services/DeviceEndpoint.swift`, endpoint set/clear and gateway update, lines 13–39](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/DeviceEndpoint.swift#L13-L39)
- **M-07:** [
  `Sources/EMProxyImpl.swift`, optional WireGuard handshake/proxy implementation entry, lines 90–130](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/EMProxyImpl.swift#L90-L130)

### Native backend repositories

- **I-01 — IDevice, `3e55c8486b2057e40c1f74aaaa1155c82341cf76`:** [
  `ffi/src/lockdown.rs`, direct Lockdown connect, lines 32–57](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/lockdown.rs#L32-L57); [RSD Lockdown connect, lines 75–96](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/lockdown.rs#L75-L96); [pairing-backed session start, lines 140–155](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/lockdown.rs#L140-L155); [StartService returned port/SSL fields, lines 173–195](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/lockdown.rs#L173-L195); [
  `ffi/src/afc.rs`, AFC client entry, line 152](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/afc.rs#L152); [
  `ffi/src/misagent.rs`, profile installation, lines 108–124](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/misagent.rs#L108-L124); [
  `ffi/src/remote_pairing_lockdown.rs`, RP Lockdown service connection, lines 40–64](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/ffi/src/remote_pairing_lockdown.rs#L40-L64)
- **B-01 — libimobiledevice-xcframework, `0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a`:** [
  `src/lockdown.c`, Lockdown client creation and query, lines 615–696](https://github.com/SideStore/libimobiledevice-xcframework/blob/0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a/src/lockdown.c#L615-L696);
  broader artifact and route boundary is in [LIBIMOBILEDEVICE.md §§8, 19](LIBIMOBILEDEVICE.md#8-transport-architecture)
- **E-01 — EMProxy, `6e117e140ca7cff4ff106bdefa18147552a0e592`:** pinned source checkout is `ref/sources/em_proxy`; the
  integration claims in this audit rely on the pinned SideStore boot/wrapper entries [S-04] and Minimuxer entry [M-07].
  Deep protocol review is deferred.

## 25. Final audit verdict

**Static audit completeness:** the pinned LocalDevVPN app, extension, project configuration, entitlements, URL surfaces,
settings, packet loop, logs and dependencies were inspected, and the pinned consumer/backend boundaries were traced. The
repository revisions and clean source worktrees were verified.

**Confirmed integration contract:** LocalDevVPN supplies a configured external IPv4 packet route and packet reflection;
SideStore activates it by URL; Minimuxer independently observes endpoints, probes TCP and then checks a device
identity/backend. VPN status, route reachability, authenticated device identity and operation-service readiness are
separate states. byStore should retain LocalDevVPN as an external app and prefer IDevice for its initial device backend.

**Unverified iOS behavior:** local service hairpin delivery, on-demand rule interpretation, user authorization prompts,
provider shutdown/reassertion, iOS 26.4 interface compatibility, dynamic RP/RSD service routing, distribution/signing
and cross-app callback timing.

**Physical-device validation:** mandatory before claiming supported-device connectivity, Lockdown/RP readiness,
AFC/install/profile refresh success, reconnect behavior, or safety under tunnel loss. The §22 matrix is not executed.

**Production readiness:** not established. This document is a static source audit, not a runtime, signing, security
certification or release-readiness result.
