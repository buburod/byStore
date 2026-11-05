# RemotePairingKit source architecture, security, ABI and integration audit

## 1. Audit metadata and pinned revisions

- **Audit date:** 2026-11-05 (Europe/Lisbon).
- **Scope:** read-only static inspection of pinned RemotePairingKit, its C/C++ implementation and build declarations,
  its exact Minimuxer consumer, and targeted IDevice/SideStore boundaries.
- **Parent revision:** byStore branch `dev`, `33c85434ca90fac4586bb2e6e6100a39a4ae83b7` at audit start.
- **Result:** source audit only. No build, test, package resolution, binary download, pairing-record access,
  device/network/authentication operation, source checkout modification, staging, commit or push occurred.
- **Local project preservation:** only the explicitly authorized Markdown references are intended to change; no
  application source or configuration was edited.

| Reference                                   | Path                                       | Expected and observed revision             | Worktree |
|---------------------------------------------|--------------------------------------------|--------------------------------------------|----------|
| RemotePairingKit                            | `ref/sources/RemotePairingKit`             | `e3f70d16c0c551540a533a39d540e78e5b0a60a8` | clean    |
| Minimuxer                                   | `ref/SideStore/Dependencies/minimuxer`     | `12be70dc2627307a16bfd2dc7a009080d5bec909` | clean    |
| IDevice                                     | `ref/sources/idevice`                      | `3e55c8486b2057e40c1f74aaaa1155c82341cf76` | clean    |
| SideStore                                   | `ref/SideStore`                            | `cd260851ae99bf1fc946b123db24e89c8cd21dc6` | clean    |
| libimobiledevice XCFramework source/wrapper | `ref/sources/libimobiledevice-xcframework` | `0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a` | clean    |
| OpenSSL wrapper and local XCFramework       | `ref/sources/OpenSSL`                      | `fdc9231384f37f053dffe058fd6dfc6c5072dae5` | clean    |
| EMProxy                                     | `ref/sources/em_proxy`                     | `6e117e140ca7cff4ff106bdefa18147552a0e592` | clean    |
| LocalDevVPN                                 | `ref/external-apps/LocalDevVPN`            | `af3fd697803ada4ac2b8d518358f5ab0a534844c` | clean    |

The parent `.gitignore` ignores `/ref/`; reference repositories were read in place and not changed. Evidence labels are
**Verified** (directly established by source/configuration), **Inferred** (reasoned consequence not independently
demonstrated), **Unverified** (requires missing artifact or runtime/device evidence), and **Not found** (a scoped source
search found no implementation). Security severity is a source-risk ranking, not a CVSS score. Static exposure does not
establish an exploitable attack.

## 2. Executive technical summary

**Verified:** RemotePairingKit is a C++17 implementation of an Apple Remote Pairing client and tunnel stack. It exposes
C headers and opaque handles, parses/generates pairing identities, implements pair-verify and initial SRP pair-setup,
derives ChaCha20-Poly1305 keys, attempts OpenSSL TLS 1.2 PSK for CDTunnel, implements IPv6/TCP in userspace, performs an
in-tree HTTP/2/RemoteXPC-style RSD handshake, and exposes generic plist/raw service streams. The C ABI wrapper is in
`src/rppairing.cpp`; identity serialization is in
`src/rppairing_file.cpp`. [R01](#r01) [R02](#r02) [R04](#r04) [R05](#r05) [R06](#r06)

**Verified:** Minimuxer imports the RPK C API only in `LibimobiledeviceGateway`; a separate IDevice FFI also exports
some symbols beginning `rppairing_`, but those belong to the Rust backend and are not this C++ library. The ordinary
lib-gateway RP path has two gates: the core usbmux restart rejects a conventional three-field RP plist without
`UDID` (an extra `UDID` can satisfy that gate), and `syncStart` clears `cachedUDID` then never sets it for RP. The
later `verifyInitialized` guard therefore still blocks `withRPClient` and `syncFetchUDID`; the latter checks the guard
before it could query RSD. This is a static control-flow result, not a runtime experiment. [M01](#m01) [M02](#m02)

**Security conclusion:** source contains material peer-authentication, response-validation, memory-boundary and parser
concerns. In particular, pair-verify does not verify a peer signing identity, the final response can be accepted without
a valid success-state check, and peer-controlled CDTunnel MTU can produce a precise 16-bit length wrap and out-of-bounds
copy at MTU 65,536 with a 65,476-byte stream chunk. No exploit, build, ABI symbol export, actual TLS negotiation,
device pairing or service operation was tested.

**byStore recommendation:** do not make RPK a required dependency for the minimal initial app. Keep device transport
behind a narrow backend boundary and add an RP backend only when a concrete requirement justifies it, after
bootstrap/reachability, peer identity policy, native lifetime controls and device tests are addressed. Keep LocalDevVPN
as the separate external app; it is a network-route provider, not an RPK service.

## 3. Repository architecture

RPK is a public C façade over internal C++ classes. The package declares no source package dependencies; OpenSSL is the
sole declared package/binary target. Tunnel and RSD layers are implemented in-tree, rather than delegated to Minimuxer,
IDevice, RemoteXPC, or libimobiledevice.

~~~mermaid
flowchart TB
    Consumer[Minimuxer LibimobiledeviceGateway]
    Headers[Public C headers and opaque handles]
    ABI[C ABI wrappers: identity, pairing, tunnel, RSD, streams]
    Pair[Pairing client and framed JSON transport]
    Crypto[Crypto helpers, SRP, TLV8, OPACK]
    TLS[OpenSSL PSK client; TLS 1.2 policy attempted]
CDT[CDTunnel metadata and packet transport]
TCP[Userspace IPv6 and TCP streams]
RSD[HTTP/2 plus hand-built RemoteXPC handshake and RSD parser]
Service[Generic plist/raw service stream]
SSL[OpenSSL SSL and Crypto libraries]
Consumer --> Headers --> ABI
ABI --> Pair
Pair --> Crypto
Pair --> TLS
TLS --> SSL
TLS --> CDT --> TCP
TCP --> RSD --> Service
~~~

This is the inspected source architecture, not an assertion that every call is reachable through the pinned consumer or
works against a device. RSD/service handles and streams borrow the parent tunnel; the C ABI does not encode that
lifetime in types. [R02](#r02) [R05](#r05) [R06](#r06) [R07](#r07)

## 4. Complete source inventory

The tracked repository consists of build/package metadata, three public headers, the following C++ modules and two
tools. Build outputs (`build/`, `libs/`) are ignored and absent from the inspected checkout. There are no submodules, no
separate examples tree, no generated headers and no prebuilt RPK XCFramework in this repository revision. The table
groups by module role without omitting implementation files.

| Path(s)                                                    | Responsibility and state                                                                                         | Status / relevance                                                                                                                                                   |
|------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `include/rppairing/rppairing.h`                            | C function declarations, opaque client/tunnel/RSD/stream handles and PIN callback                                | Public API declaration; Minimuxer imports this surface. Binary exports unverified.                                                                                   |
| `include/rppairing/rppairing_types.h`                      | Error and TLV enums; fixed identity/tunnel structs                                                               | Public ABI data layout; no ABI versioning or nullability annotations.                                                                                                |
| `include/rppairing/rppairing_file.h`                       | Identity create/parse/serialize/free declarations                                                                | Public record helpers; Minimuxer calls parse only.                                                                                                                   |
| `src/rppairing.cpp`                                        | C ABI wrappers; pair state, JSON envelope helpers, pair-verify/setup, listener, tunnel/RSD/stream opaque objects | Main entry points and parent/child lifetime graph. Direct gateway use is partial.                                                                                    |
| `src/rppairing_file.cpp`                                   | Ed25519 identity generation and ad hoc XML tag/base64 parser/serializer                                          | Identity implementation; no general plist dependency.                                                                                                                |
| `src/rppairing_crypto.cpp`, `src/rppairing_crypto.h`       | OpenSSL EVP operations: HKDF-SHA512, X25519, Ed25519, ChaCha20-Poly1305, hashes, UUIDv3 and Base64               | Cryptographic helper layer; direct call status is inconsistently checked.                                                                                            |
| `src/rppairing_srp.cpp`, `src/rppairing_srp.h`             | Custom SRP-3072/SHA-512 client and server-proof state                                                            | Pair-setup only; secret BIGNUM/vector clearing and constant-time proof comparison are not implemented consistently.                                                  |
| `src/rppairing_tlv8.cpp`, `src/rppairing_tlv8.h`           | TLV8 serialize/parse/collect                                                                                     | Pairing message encoding; parser validates per-entry bounds but has no independent total cap.                                                                        |
| `src/rppairing_opack.cpp`, `src/rppairing_opack.h`         | Internal OPACK value encoder/decoder                                                                             | Pair-setup device-info encoding uses it; decoder is not used by active RSD parsing. Decoder lacks some extended-length/float decoding and an explicit recursion cap. |
| `src/rppairing_transport.cpp`, `src/rppairing_transport.h` | POSIX TCP connect and `RPPairing` + u16 length + JSON framing                                                    | Blocking pairing transport with boolean error collapse.                                                                                                              |
| `src/rppairing_tls_psk.cpp`, `src/rppairing_tls_psk.h`     | OpenSSL TLS client that attempts TLS 1.2 PSK settings                                                            | Tunnel TLS transport; PSK is its selected authentication mechanism, not certificate validation; setter results and negotiated suite are unverified.                  |
| `src/rppairing_cdtunnel.cpp`, `src/rppairing_cdtunnel.h`   | CDTunnel handshake, packet read/write, background packet-reader thread, raw stream registry                      | Owns TLS socket/thread and dispatches packets to `VirtualTcpStream*`.                                                                                                |
| `src/rppairing_tcp.cpp`, `src/rppairing_tcp.h`             | Userspace IPv6/TCP header generation, handshake, ACK/retry queues and receive buffers                            | Provides virtual TCP for RSD and service streams; not a general kernel TCP stack.                                                                                    |
| `src/rppairing_rsd.cpp`, `src/rppairing_rsd.h`             | HTTP/2 framing, handcrafted RemoteXPC handshake and heuristic service/port extraction                            | In-tree, incomplete/heuristic service discovery. Does not implement service protocols.                                                                               |
| `tools/rppairing_cli.cpp`                                  | Manual CLI: connect, pair, persist, request tunnel                                                               | CLI tool, not a test suite; not run.                                                                                                                                 |
| `tools/test_tcp.cpp`                                       | Mock packet router/server and virtual TCP streaming scenarios                                                    | Test-only source; not registered in CMake or CI test execution. It does not exercise a device, pairing, TLS, RSD or OpenSSL.                                         |
| `Package.swift`                                            | SwiftPM target/product definition and OpenSSL binary target                                                      | Consumer package graph and platform declaration.                                                                                                                     |
| `CMakeLists.txt`                                           | C++17 static library and CLI build                                                                               | Explicit source list omits `rppairing_tcp.cpp` and `rppairing_rsd.cpp`; likely unresolved symbols for the CLI/library graph is **Inferred**, not build-tested.       |
| `justfile`                                                 | Apple SDK slice compilation and XCFramework archive recipe                                                       | Globs `src/*.cpp`, therefore includes TCP/RSD, but archives only RPK objects; OpenSSL remains a consumer link dependency.                                            |
| `.github/workflows/ci.yml`                                 | macOS CI recipe for XCFramework artifact/release workflow                                                        | Source configuration inspected only; CI was not invoked.                                                                                                             |
| `.gitignore`, `README.md`, `LICENSE`                       | Excludes build outputs, describes intended support, provides AGPL-3.0 text                                       | README/platform claims are not runtime evidence. Preserve license text and qualification.                                                                            |

### Private C++ interface inventory

These declarations are internal to the RPK target; they are not part of the supported C ABI and have no external
ABI/export guarantee. They are listed to make the native implementation surface discoverable.

| Header / type                                            | Declared methods and role                                                                                                                                                               | Ownership/state note                                                                                                      |
|----------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------------------|
| `rppairing_crypto.h` — `Crypto`                          | `random_bytes`, `hkdf_sha512`, `x25519_keypair`, `x25519_dh`, `ed25519_keypair`, `ed25519_sign`, `ed25519_verify`, ChaCha encrypt/decrypt, `sha512`, `uuidv3_dns`, Base64 encode/decode | Static helpers; byte buffers are caller-owned, encoded/decrypted vectors are output references.                           |
| `rppairing_srp.h` — `SrpClient3072`                      | constructor/destructor, `init`, `generate_client_public`, `process_server_public`, `verify_server_proof`, `session_key`                                                                 | Owns OpenSSL BIGNUM/BN_CTX and secret vectors; session key returned by const reference, valid only for object lifetime.   |
| `rppairing_tlv8.h` — `TlvEntry`, `Tlv8`                  | `serialize`, `deserialize`, `collect`, `contains`                                                                                                                                       | TLV values use vectors; deserializer writes to caller output vector.                                                      |
| `rppairing_opack.h` — `OpackType`, `OpackValue`, `Opack` | Value makers for bool/int/real/string/data/array/dict; `encode`, `decode`; private recursive `encode_inner`/`decode_inner`                                                              | Value trees own STL storage. Data pointer factory copies input bytes.                                                     |
| `rppairing_transport.h` — `Transport`                    | constructor/destructor, `connect`, `disconnect`, `is_connected`, `send_message`, `recv_message`, `send_exact`, `recv_exact`                                                             | Owns POSIX fd; framing is RPPairing magic + u16 length + JSON.                                                            |
| `rppairing_tls_psk.h` — `TlsPskClient`                   | constructor/destructor, `connect`, `disconnect`, `is_connected`, `send`, `recv`, `recv_exact`, `psk`                                                                                    | Owns fd/SSL_CTX/SSL/PSK vector; `psk()` returns borrowed const reference.                                                 |
| `rppairing_cdtunnel.h` — `CdTunnel`                      | constructor/destructor, `connect`, `close`, `is_open`, `info`, virtual packet send/receive, register/unregister stream, active stream count; private reader loop                        | Owns TLS transport, atomic reader flag, thread and mutexes; registry stores borrowed raw stream pointers.                 |
| `rppairing_tcp.h` — `VirtualTcpStream`                   | constructor/destructor, `connect`, `close`, `send`, `recv`, `recv_exact`, `is_connected`, `src_port`, `mss`, `handle_incoming_packet`; private packet builder/checksum                  | Borrows `CdTunnel&`; owns queues/buffers and synchronization primitives.                                                  |
| `rppairing_rsd.h` — `RsdService`, `RsdClient`            | `RsdClient` constructor/destructor, `connect`, `get_service_port`, `services`; private `perform_handshake` and service parser                                                           | Borrows `CdTunnel&`; service map owns names/entries. `RsdService` fields include port, entitlement and `uses_remote_xpc`. |

C ABI wrapper functions are the only public callable surface found. C++ classes in `src/*.h` are private implementation
APIs. `Crypto::ed25519_verify`, `Crypto::random_bytes`, and OPACK decode exist but are not used by the active
pair-verify/RSD consumer path in this revision. The mock TCP test and CLI do not establish device
compatibility. [R01](#r01) [R12](#r12) [R02](#r02) [R03](#r03) [R04](#r04) [R05](#r05) [R06](#r06) [R07](#r07) [R08](#r08)

## 5. Build system and dependencies

| Concern               | Verified source declaration                                                                                                | Audit interpretation                                                                                                                                                   |
|-----------------------|----------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| Language              | C++17 in `Package.swift`, CMake and `justfile`                                                                             | No compiler or target build was run.                                                                                                                                   |
| SwiftPM               | Product `RPPairing`; target path `.`, sources `src`, public headers `include`; iOS 14 and macOS 11                         | Package deployment declarations, not proven runtime support.                                                                                                           |
| OpenSSL binary target | URL for release `3.6.2000`, checksum `37846a8bd302cb2443eff47f1045ab844d0cd40bf82cc6159cfad9aa5c3eff9e`                    | Direct runtime link dependency declared by SwiftPM. The release archive was not downloaded or checksum-checked.                                                        |
| CMake                 | `find_package(OpenSSL REQUIRED)`; static `rppairing`; links `OpenSSL::SSL` and `OpenSSL::Crypto`                           | Explicit sources omit RSD/TCP while the RPK wrapper references them. Expected link failure is inferred, not demonstrated.                                              |
| Apple `justfile`      | Builds iOS device arm64, iOS Simulator arm64/x86_64 and macOS arm64/x86_64 with `-O3 -fPIC`; minimum flags iOS 14/macOS 11 | Compiles all `src/*.cpp`; creates RPK static archives and XCFramework. Not run. Does not bundle OpenSSL into the RPK static archive.                                   |
| README claim          | Describes iOS 17+, macOS, tvOS and visionOS support                                                                        | Package/recipe list only iOS/macOS; README claims are not confirmed by source build or runtime. No RPK tvOS/xros slice is declared in its recipe.                      |
| CI                    | macOS runner installs build tools and calls XCFramework recipe; release steps exist in workflow                            | Workflow definition read; no CI execution or artifact inspection.                                                                                                      |
| Licensing             | RPK `LICENSE` is AGPL-3.0 text; OpenSSL component has separate licensing/notices                                           | RPK license’s “only-or-later” grant qualification remains unresolved in existing dependency records. Preserve legal review; no redistribution conclusion is made here. |

The repository has no SwiftPM source dependencies other than the `OpenSSL` binary target. At runtime RPK needs OpenSSL
SSL/Crypto, Apple/POSIX socket/thread facilities, and its own implementation modules. `justfile` uses local Homebrew
`openssl@3` headers as a compile-time include path, while the consumer SwiftPM target separately declares an OpenSSL
XCFramework. Whether those exact headers and linked framework binaries match the archive artifact is **Unverified**. The
local OpenSSL wrapper checkout contains an XCFramework and headers that identify OpenSSL 3.6.2; that is not proof the
RPK SwiftPM URL resolved to the same bytes or that the final app embeds/links them correctly. [R09](#r09) [R10](#r10)

## 6. Public API and ABI catalog

The public headers declare **26 C function interfaces** and the source contains corresponding `extern "C"` definitions.
Header declarations, source definitions and compiled binary exports are different evidence classes: header/source
presence is verified; no built archive or `nm`/link inspection was produced, so **binary exports and ABI compatibility
are unverified**. No generated symbol map, ABI version, C++ public ABI, ownership annotations or nullability annotations
were found. [R01](#r01) [R02](#r02)

Unless a row says otherwise, inputs are borrowed for the synchronous call; output structs/buffers are caller-provided;
opaque handles are caller-owned only after success; errors are `rppairing_error_t`; and no API is declared thread-safe.
Null checks are incomplete and there is no exception boundary around C++ allocation/string code.

| Group            | Symbol and key parameters                                                       | Return/output contract; error and cleanup                                                                                                                            |
|------------------|---------------------------------------------------------------------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| Identity         | `rppairing_identity_generate(hostname, identity)`                               | Ed25519 identity written to caller struct; hostname may be null. Invalid arg/crypto errors; no heap output.                                                          |
| Identity         | `rppairing_identity_from_plist(plist_xml, len, identity)`                       | Decodes base64 `public_key`/`private_key` into fixed struct; parser actually searches XML text. Invalid/malformed data returns enum; identifier may be absent/empty. |
| Identity         | `rppairing_identity_to_plist(identity, &plist_xml, &out_len)`                   | Allocates XML with `malloc`; caller releases with `rppairing_plist_free`.                                                                                            |
| Identity         | `rppairing_plist_free(plist_xml)`                                               | Frees only the identity serializer’s allocated buffer. Null-safe in source.                                                                                          |
| Client lifecycle | `rppairing_client_new(device_host, port, hostname, &client)`                    | Opens pairing TCP transport and returns opaque client on success; host/hostname are copied. Caller calls `rppairing_client_free`.                                    |
| Client lifecycle | `rppairing_client_free(client)`                                                 | Disconnects transport and deletes handle; null-safe.                                                                                                                 |
| Logging          | `rppairing_set_debug_level(level)`                                              | Mutates process-global debug level; not synchronized per client.                                                                                                     |
| Pairing          | `rppairing_pair_verify(client, identity)`                                       | Mutates client keys/state. Returns connection, verify, malformed-TLV or crypto errors; no reset guarantee on failure.                                                |
| Pairing          | `rppairing_pair_setup(client, identity, pin_callback, user_data)`               | Runs consent/SRP and overwrites identity on success; callback result is borrowed and copied immediately. Source defaults empty/missing PIN to `000000`.              |
| Pairing          | `rppairing_connect(client, identity, pin_callback, user_data)`                  | Calls verify, then setup after **any** verify error, including transport/protocol error. Not used by Minimuxer.                                                      |
| Key              | `rppairing_get_encryption_key(client, key_buf, &key_len)`                       | Caller supplies capacity in `*key_len`; copies session key and replaces length. Caller must protect/clear secret.                                                    |
| Listener         | `rppairing_create_tunnel_listener(client, &tunnel_port)`                        | Requires `is_paired` and key; sends encrypted listener RPC, returns narrowed port.                                                                                   |
| Tunnel           | `rppairing_tunnel_connect(host, port, encryption_key, key_len, &info, &tunnel)` | Opens TLS-PSK/CDTunnel, returns caller-owned opaque tunnel and metadata on success. Key borrowed. Free with `rppairing_tunnel_close`.                                |
| Tunnel           | `rppairing_tunnel_send_packet(tunnel, packet, len)`                             | Sends raw bytes; packet borrowed. Null tunnel checked, packet pointer/length not comprehensively validated.                                                          |
| Tunnel           | `rppairing_tunnel_recv_packet(tunnel, buf, cap, &received_len, timeout_ms)`     | Writes caller buffer and optional length; timeout/closed/size errors collapse to enum values.                                                                        |
| Tunnel           | `rppairing_tunnel_is_open(tunnel)`                                              | Boolean; null returns false.                                                                                                                                         |
| Tunnel           | `rppairing_tunnel_close(tunnel)`                                                | Closes and deletes opaque handle; do not reuse or double-close. Parent must outlive dependent RSD/streams.                                                           |
| RSD              | `rppairing_rsd_connect(tunnel, &rsd)`                                           | Connects/handshakes RSD through tunnel; returns RSD handle borrowing tunnel; free before tunnel close.                                                               |
| RSD              | `rppairing_rsd_get_service_port(rsd, name, &port)`                              | Exact/suffix/prefix/substring search; returns port or `RPPAIRING_E_TUNNEL_FAILED` when absent.                                                                       |
| RSD              | `rppairing_rsd_free(rsd)`                                                       | Deletes RSD handle; does not own/free tunnel. Null-safe.                                                                                                             |
| Service stream   | `rppairing_connect_service_stream(tunnel, port, &stream)`                       | Opens virtual TCP stream to RSD server address/port; handle borrows parent tunnel.                                                                                   |
| Service stream   | `rppairing_service_stream_send_plist(stream, xml, len)`                         | Sends u32 big-endian length then raw plist; length narrowed to u32 without overflow guard.                                                                           |
| Service stream   | `rppairing_service_stream_recv_plist(stream, &xml, &len, timeout_ms)`           | `malloc`-allocates XML after a 10 MiB frame cap; caller frees with C `free` (no RPK-specific free declaration).                                                      |
| Service stream   | `rppairing_service_stream_send_raw(stream, data, len)`                          | Sends arbitrary bytes on service stream; input borrowed.                                                                                                             |
| Service stream   | `rppairing_service_stream_recv_exact(stream, buf, len, timeout_ms)`             | Fills caller buffer or reports timeout/failure; no partial byte count.                                                                                               |
| Service stream   | `rppairing_service_stream_close(stream)`                                        | Closes/deletes stream; destructor unregisters its source port. Parent must remain alive through close.                                                               |

Exact enum constants and values are `RPPAIRING_E_SUCCESS=0`, `RPPAIRING_E_INVALID_ARG=-1`, `RPPAIRING_E_CONN_FAILED=-2`,
`RPPAIRING_E_VERIFY_FAILED=-3`, `RPPAIRING_E_SETUP_FAILED=-4`, `RPPAIRING_E_SSL_ERROR=-5`,
`RPPAIRING_E_TUNNEL_FAILED=-6`, `RPPAIRING_E_TIMEOUT=-7`, `RPPAIRING_E_UNKNOWN_ERROR=-8`,
`RPPAIRING_E_MALFORMED_TLV=-9`, `RPPAIRING_E_USER_REJECTED=-10`, `RPPAIRING_E_PIN_REQUIRED=-11`,
`RPPAIRING_E_CRYPTO_ERROR=-12`, and `RPPAIRING_E_NOT_FOUND=-13`. Some declared errors such as `RPPAIRING_E_PIN_REQUIRED`
are not consistently produced. C declarations do not document most ownership details; callers need source behavior
and [§15 Native ownership matrix](#15-native-ownership-matrix). [R01](#r01) [R02](#r02) [R11](#r11)

### Exact declaration and definition crosswalk

The header column refers to the public declarations in R01. The implementation column gives the first definition line in
R02 or R03. Pointers have no C nullability annotation; actual null checks vary by function. The API table above records
state, ownership and cleanup. “Consumer” means the pinned Minimuxer gateway, not a claim that the function is reachable
through normal facade startup.

| Exact C declaration                                                                                                                                                                                                      | Header line | Definition             | Pinned consumer                   |
|--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|------------:|------------------------|-----------------------------------|
| <code>rppairing_error_t rppairing_identity_generate(const char *hostname, rppairing_identity_t *identity);</code>                                                                                                        |          19 | rppairing_file.cpp:48  | Unused                            |
| <code>rppairing_error_t rppairing_identity_from_plist(const char *plist_xml, size_t len, rppairing_identity_t *identity);</code>                                                                                         |          22 | rppairing_file.cpp:63  | LibimobiledeviceGateway.syncStart |
| <code>rppairing_error_t rppairing_identity_to_plist(const rppairing_identity_t *identity, char **plist_xml, size_t *out_len);</code>                                                                                     |          25 | rppairing_file.cpp:88  | Unused                            |
| <code>void rppairing_plist_free(char *plist_xml);</code>                                                                                                                                                                 |          28 | rppairing_file.cpp:121 | Unused                            |
| <code>rppairing_error_t rppairing_client_new(const char *device_host, uint16_t port, const char *hostname, rppairing_client_t *client);</code>                                                                           |          27 | rppairing.cpp:133      | withRPClient                      |
| <code>void rppairing_client_free(rppairing_client_t client);</code>                                                                                                                                                      |          28 | rppairing.cpp:150      | withRPClient                      |
| <code>void rppairing_set_debug_level(int level);</code>                                                                                                                                                                  |          31 | rppairing.cpp:129      | setLogging                        |
| <code>rppairing_error_t rppairing_get_encryption_key(rppairing_client_t client, uint8_t *key_buf, size_t *key_len);</code>                                                                                               |          53 | rppairing.cpp:157      | withRPTunnel                      |
| <code>rppairing_error_t rppairing_pair_verify(rppairing_client_t client, const rppairing_identity_t *identity);</code>                                                                                                   |          34 | rppairing.cpp:167      | withRPClient                      |
| <code>rppairing_error_t rppairing_pair_setup(rppairing_client_t client, rppairing_identity_t *identity, rppairing_pin_callback_t pin_callback, void *user_data);</code>                                                  |       37–42 | rppairing.cpp:297      | Unused                            |
| <code>rppairing_error_t rppairing_connect(rppairing_client_t client, rppairing_identity_t *identity, rppairing_pin_callback_t pin_callback, void *user_data);</code>                                                     |       45–50 | rppairing.cpp:467      | Unused                            |
| <code>rppairing_error_t rppairing_create_tunnel_listener(rppairing_client_t client, uint16_t *tunnel_port);</code>                                                                                                       |          56 | rppairing.cpp:484      | withRPTunnel                      |
| <code>rppairing_error_t rppairing_tunnel_connect(const char *device_host, uint16_t tunnel_port, const uint8_t *encryption_key, size_t key_len, rppairing_tunnel_info_t *tunnel_info, rppairing_tunnel_t *tunnel);</code> |       59–66 | rppairing.cpp:557      | withRPTunnel                      |
| <code>rppairing_error_t rppairing_tunnel_send_packet(rppairing_tunnel_t tunnel, const uint8_t *packet, size_t len);</code>                                                                                               |          69 | rppairing.cpp:578      | Unused                            |
| <code>rppairing_error_t rppairing_tunnel_recv_packet(rppairing_tunnel_t tunnel, uint8_t *buf, size_t buf_len, size_t *received_len, int timeout_ms);</code>                                                              |          70 | rppairing.cpp:583      | Unused                            |
| <code>bool rppairing_tunnel_is_open(rppairing_tunnel_t tunnel);</code>                                                                                                                                                   |          71 | rppairing.cpp:588      | Unused                            |
| <code>void rppairing_tunnel_close(rppairing_tunnel_t tunnel);</code>                                                                                                                                                     |          72 | rppairing.cpp:593      | withRPTunnel                      |
| <code>rppairing_error_t rppairing_rsd_connect(rppairing_tunnel_t tunnel, rppairing_rsd_t *rsd);</code>                                                                                                                   |          76 | rppairing.cpp:605      | getActiveRSD                      |
| <code>rppairing_error_t rppairing_rsd_get_service_port(rppairing_rsd_t rsd, const char *service_name, uint16_t *port);</code>                                                                                            |          77 | rppairing.cpp:620      | withRSDService                    |
| <code>void rppairing_rsd_free(rppairing_rsd_t rsd);</code>                                                                                                                                                               |          78 | rppairing.cpp:628      | withRPTunnel                      |
| <code>rppairing_error_t rppairing_connect_service_stream(rppairing_tunnel_t tunnel, uint16_t service_port, rppairing_service_stream_t *stream);</code>                                                                   |       83–87 | rppairing.cpp:639      | withRSDService                    |
| <code>rppairing_error_t rppairing_service_stream_send_plist(rppairing_service_stream_t stream, const char *plist_xml, size_t xml_len);</code>                                                                            |       89–93 | rppairing.cpp:657      | rsdSendPlist                      |
| <code>rppairing_error_t rppairing_service_stream_recv_plist(rppairing_service_stream_t stream, char **out_plist_xml, size_t *out_xml_len, int timeout_ms);</code>                                                        |      95–100 | rppairing.cpp:677      | rsdRecvPlist                      |
| <code>rppairing_error_t rppairing_service_stream_send_raw(rppairing_service_stream_t stream, const uint8_t *data, size_t len);</code>                                                                                    |     102–106 | rppairing.cpp:705      | AFC/install helpers               |
| <code>rppairing_error_t rppairing_service_stream_recv_exact(rppairing_service_stream_t stream, uint8_t *buf, size_t len, int timeout_ms);</code>                                                                         |     108–113 | rppairing.cpp:715      | AFC/install helpers               |
| <code>void rppairing_service_stream_close(rppairing_service_stream_t stream);</code>                                                                                                                                     |         115 | rppairing.cpp:726      | withRSDService                    |

The exact declaration/definition table above is paired with this per-interface ownership and failure crosswalk. The
consumer column distinguishes implementation use from ordinary-facade reachability.

| Interface                   | Caller contract and cleanup                                                                               | Implementation behavior / important failure                                                                                                                  | Minimuxer use                |
|-----------------------------|-----------------------------------------------------------------------------------------------------------|--------------------------------------------------------------------------------------------------------------------------------------------------------------|------------------------------|
| `identity_generate`         | Caller owns fixed output struct; no free.                                                                 | Struct required, zeroed before key generation; hostname optional; crypto failure returns enum.                                                               | None                         |
| `identity_from_plist`       | Input borrowed; caller owns struct; no free.                                                              | Null/empty rejected; output zeroed; requires two decoded 32-byte values, not valid plist structure, identifier presence, or key correspondence.              | `syncStart`                  |
| `identity_to_plist`         | Allocates with `malloc`; release with `rppairing_plist_free`.                                             | `out_len` optional; NUL-terminated identifier required; output pointer is not initialized on failure.                                                        | None                         |
| `plist_free`                | Only for serializer’s malloc-owned buffer.                                                                | Null-safe `free`; wrong provenance is caller error.                                                                                                          | None                         |
| `client_new`                | Caller owns successful handle; release with `client_free`.                                                | Host/output required; hostname copied/defaulted; connect failure deletes object but leaves output untouched; C++ exceptions are uncaught.                    | `withRPClient`               |
| `client_free`               | Release once; stale/double use invalid.                                                                   | Null-safe disconnect and delete.                                                                                                                             | Deferred in `withRPClient`   |
| `set_debug_level`           | No allocated ownership.                                                                                   | Process-global unsynchronized integer; `LOG_DEBUG` emits when value > 0.                                                                                     | `setLogging`                 |
| `get_encryption_key`        | Caller supplies writable buffer and capacity in `*key_len`; protect/clear copied key.                     | Required pointers; empty key returns not-found; short capacity returns invalid-arg before copy.                                                              | `withRPTunnel`               |
| `pair_verify`               | Identity borrowed; client state mutated; no output allocation.                                            | Null handles rejected; weak final-state checks; failure does not reset key/state.                                                                            | `withRPClient`               |
| `pair_setup`                | Callback/user data borrowed synchronously; mutable identity remains caller-owned.                         | Null/empty callback result selects `000000`; M2 checked; identity and session key can change before final confirmation.                                      | None                         |
| `connect`                   | Same ownership as verify/setup.                                                                           | Runs setup after every verify error, including transport/protocol failure; no error-class filter.                                                            | None                         |
| `create_tunnel_listener`    | Caller supplies output port.                                                                              | Requires paired state/key; response decrypt checked, port is substring-parsed with unchecked `std::stoul` and u16 narrowing; exception can escape C wrapper. | `withRPTunnel`               |
| `tunnel_connect`            | Key borrowed synchronously; successful tunnel caller-owned and closed with `tunnel_close`; info optional. | Host/key/output and nonzero key length required; failed connect deletes temporary tunnel; no key-length bound here.                                          | `withRPTunnel`               |
| `tunnel_send_packet`        | Packet borrowed synchronously.                                                                            | Checks tunnel, not packet pointer/length pair.                                                                                                               | None                         |
| `tunnel_recv_packet`        | Caller owns writable buffer; received-length pointer optional.                                            | C wrapper checks tunnel only; lower layer checks capacity >= 40 but not buffer pointer. Errors collapse to enums.                                            | None                         |
| `tunnel_is_open`            | No ownership; boolean snapshot.                                                                           | Null returns false; otherwise checks TLS/fd state.                                                                                                           | None                         |
| `tunnel_close`              | Release after all borrowing RSD/stream children.                                                          | Null-safe close/delete; do not reuse handle.                                                                                                                 | Deferred in `withRPTunnel`   |
| `rsd_connect`               | Caller owns successful RSD; free before parent tunnel.                                                    | Requires tunnel/output and nonzero RSD port; fixed 10 s handshake; failed RSD object deleted.                                                                | `getActiveRSD`               |
| `rsd_get_service_port`      | Service name borrowed; caller supplies output port.                                                       | All pointers required; heuristic lookup returns tunnel-failed when no match; ambiguous matches can select another entry.                                     | `withRSDService`             |
| `rsd_free`                  | Releases RSD, not borrowed tunnel.                                                                        | Null-safe delete.                                                                                                                                            | Deferred before tunnel close |
| `connect_service_stream`    | Caller owns successful stream; close before parent tunnel.                                                | Requires tunnel, nonzero port, output; stream borrows tunnel; 10 s connect; failed object deleted.                                                           | `withRSDService`             |
| `service_stream_send_plist` | XML borrowed synchronously.                                                                               | Requires nonnull/nonempty input; narrows `size_t` to u32 without range check; sends prefix then XML.                                                         | `rsdSendPlist`               |
| `service_stream_recv_plist` | Successful output malloc-owned; release with libc `free`, not `plist_free`.                               | Requires output pointers; accepts 1..10 MiB; frees on read failure; assigns outputs only on success.                                                         | `rsdRecvPlist`               |
| `service_stream_send_raw`   | Bytes borrowed synchronously.                                                                             | Requires nonnull/nonempty data; delegates to virtual TCP segmentation and peer-MTU-derived MSS.                                                              | AFC/install helpers          |
| `service_stream_recv_exact` | Caller owns writable buffer.                                                                              | Requires nonnull/nonempty; no explicit maximum length; exact read ends on timeout/error.                                                                     | AFC/install helpers          |
| `service_stream_close`      | Close before parent tunnel; release once.                                                                 | Null-safe TCP close/unregister then delete.                                                                                                                  | Deferred in `withRSDService` |

The C API dependency graph and exposed/internal boundary are:

~~~mermaid
flowchart LR
    Header[rppairing.h and types/file headers]
    Identity[identity API]
    Client[client and pairing API]
    Tunnel[tunnel API]
    RSD[RSD API]
    Stream[service stream API]
    Internal[private C++ implementation]
    Header --> Identity --> Internal
    Header --> Client --> Internal
    Client --> Tunnel --> Internal
    Tunnel --> RSD --> Internal
    Tunnel --> Stream --> Internal
~~~

## 7. Identity and pairing-record model

`rppairing_identity_t` has fixed arrays `public_key[32]`, `private_key[32]` and `identifier[64]`. The serializer emits
XML plist string/base64 values named `public_key`, `private_key` and `identifier`. There is no explicit format-version
field. The parser requires valid base64 public/private values of exactly 32 bytes; it accepts an absent/empty identifier
and truncates longer identifiers to the struct field. `identity_generate` creates Ed25519 keys and a UUIDv3 DNS-name
identifier based on hostname (or default); it does not use a device UDID as the identity. [R03](#r03)

| Validation property            | RPK parser result            | Evidence and limitation                                                                                                                                                                      |
|--------------------------------|------------------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| Syntactic plist correctness    | **Not established**          | Searches literal `<key>…</key>` and the next `<data>`/`<string>` tag; this is not structural XML plist parsing. Binary plist is claimed by header comment but unsupported by implementation. |
| Required-field presence        | **Verified, partial**        | `public_key` and `private_key` values required; identifier is not enforced.                                                                                                                  |
| Key lengths / structure        | **Length only**              | Both decoded values must be 32 bytes; RPK does not validate Ed25519 public-key encoding or prove that the private bytes are usable.                                                          |
| Private/public correspondence  | **Not established**          | Parser does not derive/compare public key from private key.                                                                                                                                  |
| Certificate/key correspondence | **Not applicable / absent**  | This three-field RP record has no certificate field; RPK has no certificate parser or certificate-to-key check in this flow.                                                                 |
| Cryptographic usability        | **Not established by parse** | No sign/verify self-test or consistency check occurs at load.                                                                                                                                |
| Peer identity                  | **Not established**          | Record stores controller/host keys, no persisted peer signing key.                                                                                                                           |
| Expected-device identity       | **Not established**          | No expected device key/certificate/UDID comparison in the RPK record or pair-verify response.                                                                                                |
| Actual device trust/readiness  | **Not established**          | Parsing is local structure handling, not authentication or device operation.                                                                                                                 |

`identity_to_plist` takes identifier as a C string, requiring a NUL within the fixed buffer to avoid out-of-bounds
string construction. The serializer uses malloc/free via `rppairing_plist_free`. The private key is stored in plaintext
base64 when serialized; there is no encryption-at-rest, keychain integration or secure erase. Minimuxer first uses its
`PairingFileParser`, then passes the original text to RPK. IDevice’s independent plist parser accepts XML/binary through
its plist library, requires identifier and 32-byte keys, and can carry optional `alt_irk`/`generated_by`; RPK ignores
those extra fields. IDevice validates the encoded public key as an Ed25519 verifying key, but its loader also does not
compare it with the verifying key derived from the loaded private signing key. Neither parser alone proves
private/public correspondence or device trust. The record format has no integrity wrapper; protection against local
record substitution depends on caller storage/access controls outside this parser. [R03](#r03) [M01](#m01) [D01](#d01)

## 8. Connection lifecycle

The implementation uses two TCP connections: framed pairing control and a separately opened TLS-PSK tunnel. The public
`rppairing_connect` helper combines verify/setup fallback, but Minimuxer calls pair-verify directly. A successful
pair-verify return is not equivalent to authenticated expected-device identity or service readiness.

~~~mermaid
sequenceDiagram
    participant App as Minimuxer gateway
    participant API as RPK C API
    participant Peer as Remote Pairing endpoint
    participant TLS as CDTunnel endpoint
    participant RSD as RSD service
    App ->> API: client_new(host, pairing port, hostname)
    API ->> Peer: TCP + RPPairing framing
    App ->> API: pair_verify(identity)
    API ->> Peer: attemptPairVerify / wireProtocolVersion 19
    API ->> Peer: verifyManualPairing State 1 + ephemeral X25519
    Peer -->> API: State 2 + peer X25519 + proof/data
    API ->> Peer: State 3 + encrypted host identifier/signature
    Peer -->> API: final response (success checks incomplete)
    App ->> API: create_tunnel_listener()
    API ->> Peer: encrypted createListener RPC
    Peer -->> API: encrypted listener port
    App ->> API: get_encryption_key(), tunnel_connect()
    API ->> TLS: second TCP + PSK (TLS 1.2 policy attempted) + CDTunnel request
    TLS -->> API: CDTunnel address/netmask/RSD port/MTU
    App ->> API: rsd_connect()
    API ->> RSD: userspace TCP + HTTP/2 + RemoteXPC-style handshake
    RSD -->> API: heuristic service names/ports
    App ->> API: connect_service_stream(port)
    API -->> App: generic stream; app implements service protocol
~~~

The client socket has no public reconnect or cancellation API. Client creation uses address resolution and a TCP connect
timeout; sends/receives can block. The tunnel owns the TLS socket and reader thread. Services are separate virtual TCP
streams within that tunnel. Closing tunnel while dependent stream/RSD remains live violates source lifetime
assumptions. [R02](#r02) [R04](#r04) [R05](#r05) [R06](#r06)

## 9. Pair verification

`rppairing_pair_verify` in `src/rppairing.cpp` performs this sequence:

1. Sends a plaintext `attemptPairVerify`/version 19 envelope and reads a response. It does not validate the response
   envelope, peer origin, sequence number, or negotiated version.
2. Creates an ephemeral X25519 key and sends TLV State 1. It reads the next framed message and finds `data` with a
   substring JSON scanner.
3. Base64/TLV parsing is checked here; ErrorResponse is rejected and a 32-byte peer X25519 public key is required.
   The TLV State is not checked. Any State 2 `ENCRYPTED_DATA` proof is not decrypted or inspected.
4. Computes X25519 and stores the raw shared secret as `encryption_key`; derives the Pair-Verify AEAD key with
   HKDF-SHA512, but ignores the HKDF return value.
5. Signs `host ephemeral || local identifier || peer ephemeral` with the record’s private Ed25519 key. It encrypts
   Identifier and Signature TLVs with ChaCha20-Poly1305 and the fixed `PV-Msg03` nonce, then sends State 3.
6. Requires another correctly framed transport message. If a nonempty `data` substring exists, Base64/TLV parse
   results are ignored and only a parsed ErrorResponse rejects. Missing data, failed decoding, malformed/empty TLV,
   and a response with no expected State 4 can still reach main-key derivation and `is_paired = true`.

**Implemented proof versus missing proof:** the host signature proves to a peer that this client can use the local
private key (assuming it matches the paired public key at the peer). RPK does not decrypt/check the peer’s encrypted
State 2 proof, verify a peer Ed25519 signature, or compare a peer key/certificate/device ID with an expected value in
the local record. `Crypto::ed25519_verify` exists but this path does not call it. There is no certificate in the RP
record. The pair-control transport in RPK is plain TCP with `RPPairing` framing; no separate authenticated channel is
configured in this code. A caller or external route could add trust, but none is guaranteed by the inspected gateway.

If an attacker can control or alter that endpoint exchange and no external authenticated path binds the target, the
attacker-selected X25519 key lets that endpoint compute the same shared secret and potentially impersonate the
subsequent PSK tunnel/RSD peer. This is a conditional consequence of the missing binding, not a demonstrated attack;
the protocol owner’s intended trust model and real network feasibility remain unverified. Pair failures can leave
partially updated keys, and `is_paired` is not reset at entry, so reusing a client after failure can retain stale or
mixed state. Minimuxer creates a client per helper and calls pair-verify directly; it does not use `rppairing_connect`.
[R02](#r02) [R04](#r04) [R08](#r08) [M01](#m01)

## 10. Initial pairing and consent

`rppairing_pair_setup` sends Method 0/State 1 `setupManualPairing`. It requires an initial framed reply within 15
seconds; if raw JSON contains `awaitingUserConsent`, it waits up to 60 seconds for another frame. The raw substring
`pairingRejected` maps to `RPPAIRING_E_USER_REJECTED`; otherwise the implementation extracts `data` by substring,
ignores Base64/TLV parse returns, and checks only that collected salt and server public value are nonempty. It does not
require the expected TLV state or validate their protocol lengths at this point.

The PIN callback is optional and returns a borrowed `const char *` that is copied immediately. The implementation
starts with PIN `000000`; that default is used when there is no callback, the callback returns null, or it returns an
empty string. A nonempty callback value overrides it. This is an implementation default, not a proof that the endpoint
is the intended device. The SRP-3072/SHA-512 exchange does verify the 64-byte M2 server proof with
`SrpClient3072::verify_server_proof`; that proves knowledge of the PIN-derived SRP secret for this exchange, not an
independently expected device identity.

After M2, the code replaces the caller’s identity with a freshly generated Ed25519 identity, derives setup/signing
keys, signs host fields, and emits encrypted State 5. Several key-generation/HKDF/sign/encrypt return values are
ignored. Device-info includes dummy IRK/MAC and placeholder serial/model values. After sending State 5, it requires a
framed response within 15 seconds but never parses its JSON/TLV, checks State 6/ErrorResponse, or decrypts/authenticates
the expected confirmation before deriving main ciphers and setting `is_paired = true`. A later failure can occur after
the caller’s identity was already replaced and the SRP session key stored. Thus a successful return requires a frame
but does not prove final peer confirmation; this weak completion check alone does not demonstrate an authentication
bypass because SRP M2 was checked. Minimuxer calls neither setup nor `connect` and exposes no PIN callback in this
integration. [R02](#r02) [R04](#r04) [M01](#m01)

## 11. Cryptographic implementation

| Mechanism                  | Purpose / implementation                                                                               | Validation and secret handling                                                                                                                                                                                                                                                       |
|----------------------------|--------------------------------------------------------------------------------------------------------|--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| OpenSSL EVP                | X25519, Ed25519 sign/key generation, ChaCha20-Poly1305, HKDF-SHA512, SHA-512 in `rppairing_crypto.cpp` | Primitive outputs are used, but caller return checks are inconsistent. `ed25519_verify` exists but pair-verify does not use it. EVP objects are freed; temporary key arrays/vectors generally are not cleansed.                                                                      |
| SRP-3072                   | Initial pairing with SHA-512, group generator 5 in `rppairing_srp.cpp`                                 | Server proof compared using `memcmp`; BIGNUM random/arithmetic/status checks are not uniform. BIGNUMs and session-key vectors are released without explicit secure clear.                                                                                                            |
| HKDF-SHA512                | Domain-separated pair-verify/setup/main message keys                                                   | Several call sites ignore failure; lengths/casts are not uniformly guarded.                                                                                                                                                                                                          |
| X25519                     | Ephemeral pair-verify DH using OpenSSL EVP                                                             | Extracted peer key length checked. No expected peer public identity binding. Ephemeral private/shared secrets are not explicitly cleansed.                                                                                                                                           |
| Ed25519                    | Generates local identity and signs local proofs                                                        | Local private key is 32 bytes; parse does not check key correspondence. Peer verification helper is present but unused in pair-verify.                                                                                                                                               |
| ChaCha20-Poly1305          | Encrypts pair state and listener RPC                                                                   | Fixed state nonce under derived key; AEAD tag checked by decrypt helper. Nonce safety depends on per-session key/counter lifecycle and has not been validated interoperably.                                                                                                         |
| TLS PSK                    | Secondary CDTunnel using OpenSSL `SSL_CTX`/`SSL`                                                       | Source attempts min=max TLS 1.2, selects two legacy PSK cipher names, and installs a client PSK callback, but ignores setter return values and never records the negotiated version/suite. No X.509 check is used in PSK mode. The PSK vector is `clear()`ed, not securely cleansed. |
| Randomness / UUID / Base64 | EVP random helper, MD5 UUIDv3, OpenSSL BIO Base64                                                      | `Crypto::random_bytes` is present but unused; UUIDv3 is deterministic from hostname. Input-size casts to OpenSSL `int` APIs need validation.                                                                                                                                         |

OpenSSL supplies primitives, not validation of this protocol composition, transcript coverage, peer identity or error
state. This is not a formal cryptographic proof. Pairing response JSON, listener response/decrypted response and
identifiers are emitted through `LOG_DEBUG` only when the process-global debug level is greater than zero (default 0).
CDTunnel handshake JSON and RSD frame/service metadata use unconditional `std::cout`. No private key or PIN callback
value was found in those statements; raw endpoint/protocol metadata may still be sensitive. [R04](#r04) [R05](#r05)
[R07](#r07) [R10](#r10)

## 12. TLS and tunnel negotiation

`rppairing_create_tunnel_listener` requires `is_paired` and an encryption key, constructs an encrypted `createListener`
request with base64 key/TCP transport, and reads one response. It decrypts the `_0` field with a server key and extracts
`port` by substring/`std::stoul`, narrowing to `uint16_t` without range/exception handling. It does not validate
response sequence/origin or listener status.

`rppairing_tunnel_connect` creates a `CdTunnel`, whose `TlsPskClient` opens a second AF_UNSPEC TCP connection. It
attempts to set both protocol bounds to TLS 1.2, sets the cipher list to
`PSK-AES256-CBC-SHA384:PSK-AES128-CBC-SHA`, installs a client PSK callback, and calls `SSL_connect`. The callback
ignores the server hint, sets the PSK identity to the empty string, and copies the caller-supplied PSK into OpenSSL’s
buffer. The min/max/cipher-list and SSL app-data/fd setter return values are not checked; the negotiated version and
cipher are not queried. Therefore the source shows an intended TLS 1.2 PSK policy, not independent proof of the
negotiated configuration or bundled OpenSSL behavior.

There is no X.509 certificate/hostname validation in this PSK path; certificate validation is not the selected
authentication mechanism. A successful handshake with a PSK suite establishes possession of the supplied PSK at the
TLS peer. Here the PSK is copied from pair-verify’s raw X25519 shared secret. Because pair-verify does not bind that
secret to an expected device identity, TLS PSK does not repair that missing identity binding. The PSK identity is
empty, and the code creates a new `SSL_CTX`/`SSL` per connect without explicit session reuse. `disconnect` calls
`SSL_shutdown`, frees SSL/CTX, closes the fd, and clears the PSK vector; `clear()` is not secure zeroization. TLS errors
collapse to false or an enum; no OpenSSL error stack is returned. The OpenSSL release archive is not fetched and no
RPK binary/negotiated session was inspected. [R05](#r05) [R10](#r10)

After TLS, the client sends `CDTunnel` magic + u16 length + JSON `clientHandshakeRequest` with requested MTU 16000,
then parses response strings/integers by naive substring lookup. It requires nonempty client/server addresses and
nonzero RSD port; address syntax, handshake status, MTU bounds and port range are not fully validated. RSD port is
narrowed from u32 to u16. The peer-returned MTU feeds directly into `VirtualTcpStream::mss`. [R05](#r05) [R06](#r06)

~~~mermaid
flowchart LR
    Verify[Pair verification state and shared key]
    Listener[Encrypted createListener RPC]
    Port[Returned listener port]
    Socket[Second TCP socket]
    TLS[PSK; TLS 1.2 policy attempted]
Handshake[CDTunnel framed JSON handshake]
Info[Client/server IPv6, RSD port, MTU]
Reader[Background packet reader]
Verify --> Listener --> Port --> Socket --> TLS --> Handshake --> Info --> Reader
~~~

TLS writes loop on `SSL_ERROR_WANT_READ/WRITE` without an event wait; reads use poll deadlines and map clean close/fatal
SSL errors to -1. Socket-option/fcntl return values are mostly ignored. No certificate fallback or reconnect logic is
present. **Verified guarantee:** a success return means `SSL_connect` returned success and the minimal CDTunnel
framing/field checks passed according to this implementation; it does not prove which configured protocol/cipher
actually negotiated. It does not establish expected device identity, valid network configuration, authenticated
RSD/service identity, successful Lockdown check-in, installation or profile refresh. Runtime behavior remains
unverified. [R05](#r05) [R06](#r06)

## 13. RSD and service discovery

RPK contains its own RSD implementation. `rppairing_rsd.cpp` manually emits HTTP/2 preface/settings/window updates,
opens streams, emits handcrafted RemoteXPC object messages (`XPC_WRAPPER_MAGIC`, format v5), and sends init/device
handshake. This is not delegated to an external RemoteXPC library. It checks the first preface/settings/window sends,
but ignores the send results for later HEADERS/DATA handshake frames and SETTINGS ACK. The reader interprets the
9-byte HTTP/2 header and allocates a vector for the 24-bit peer payload length (maximum `0xFFFFFF`, 16,777,215 bytes).
It does not validate frame stream IDs, END_STREAM, frame ordering or most frame semantics; every DATA payload is
appended to one `stream1_data` buffer regardless of stream ID. There is no aggregate byte/frame cap. Its `elapsed`
counter advances only when a header read fails, so a peer that continuously supplies frames can keep the loop running
beyond the nominal timeout. If a timed `recv_exact` consumes only part of a frame header before returning false, the
loop discards that partial header and starts a new 9-byte read, which can desynchronize framing. These are resource
and parser-integrity risks; no out-of-bounds access was established in this RSD parser. [R07](#r07)

Service discovery does not structurally decode the received RemoteXPC/XPC/plist object. It scans bytes for
`com.apple.*` names, skips some matches with a nearby `Entitlement` substring, searches up to 300 bytes later for
`Port`, then heuristically extracts a number. It succeeds once any nonempty service map exists. No protocol version,
service identity, entitlement, or association between a typed entry and its port is verified. Port lookup order is
exact name, `.remote.trusted`, `.shim.remote`, `.remote`, first map-order prefix match, then substring match, so an
ambiguous query can return a broad match.

`RsdService` declares `port` and `uses_remote_xpc` without default initializers. The parser assigns name/port only, then
copies the value into a map; reading/copying the indeterminate bool is a C++ undefined-behavior condition, though its
runtime effect was not tested and the C wrapper does not read the field here. Binary UInt64 port extraction examines
only the low four of eight value bytes and ignores nonzero upper bits. Decimal fallback narrows `std::stoul` to u16
before checking `>1024`, so some out-of-range values can wrap into an accepted port. These are source-confirmed
correctness/parser defects; no memory-corruption consequence is established. [R07](#r07)

RPK exposes only a generic stream. It has no AFC, Installation Proxy, Misagent, Lockdown, device-information or
debugging service implementation, and does not perform service check-in. Minimuxer implements those operations above the
stream. It sends RSD check-ins and reads/logs replies without semantic success validation in the affected helper. A
tunnel/RSD return is not proof the requested service operation worked. [R02](#r02) [M01](#m01)

## 14. Service streams and transport behavior

`VirtualTcpStream` builds IPv6/TCP headers in user space, chooses random ephemeral ports 50000–65000 and sequence
values, tracks in-flight segments, waits for ACKs, retries queued segments and buffers received data. It handles basic
in-order traffic and a default send window; it is not a full TCP stack (no comprehensive options, SACK/window-scale or
IPv6 extension processing). `CdTunnel::reader_loop` accepts basic IPv6 packets with next-header TCP and dispatches by
destination port through raw `VirtualTcpStream*` pointers. [R06](#r06)

The requested CDTunnel MTU is a local constant 16000, but the response MTU is peer-supplied, parsed into `uint32_t`
without a range check, and converted to `mss_ = mtu - 60` when greater than 60 (otherwise the 1440 default). For a
response MTU of 65,536, MSS becomes 65,476. `VirtualTcpStream::send` uses that value as its chunk size. In
`send_packet`, `tcp_len = 20 + payload_len` and `total_len = 40 + tcp_len` are narrowed to `uint16_t`; at a payload of
65,476 bytes, `total_len` wraps from 65,536 to zero. The code then chooses its 16,384-byte stack buffer and copies
65,476 bytes at offset 60. This is a source-proven out-of-bounds write **if** the peer returns MTU >=65,536 and a
caller sends at least the resulting MSS in one virtual stream operation. This does not mean allocation grows directly
with the MTU: the specific failure is 16-bit packet-length wrap followed by an oversized copy. A 1 MiB AFC chunk and
whole developer-image sends exist in the Swift caller, so large input is available if this otherwise-blocked backend
is made reachable. The normal Minimuxer RP path is statically blocked at this pin; the public C API can be called by
other consumers. No runtime reproduction or exploit test was performed. [R05](#r05) [R06](#r06) [M01](#m01)

Generic streams speak no service protocol. `send_plist` sends a 4-byte big-endian length plus caller XML; it narrows
`size_t` to u32 without range checking. `recv_plist` rejects zero and lengths above 10 MiB, reads exactly, and
malloc-allocates output. Raw receive sends/reads bytes with timeouts. Minimuxer then builds Lockdown check-in, AFC
packets, installation/misagent plist requests, and operation-specific parsing itself. [R02](#r02) [M01](#m01)

`tools/test_tcp.cpp` is a mock in-memory router/server program for synthetic high-volume virtual TCP data. It is not
integrated into CI and does not test real socket/TLS/RSD/pairing or target services. It was not executed. “No tests”
here means no device/protocol suite was found in the tracked build/test graph, not that the mock source contains no
assertions or scenarios. [R08](#r08)

## 15. Native ownership matrix

The C ABI uses opaque pointers/output buffers without ownership annotations. Contracts below are reconstructed from
implementations/destructors; cleanup was checked against `LibimobiledeviceGateway.swift`.

| Resource / API            | Creator                                                        | Owner after success          | Exact release / failure                                                        | Constraint                                                                                                                                   |
|---------------------------|----------------------------------------------------------------|------------------------------|--------------------------------------------------------------------------------|----------------------------------------------------------------------------------------------------------------------------------------------|
| `rppairing_identity_t`    | Caller storage; generator/parser fill struct                   | Caller                       | No free; serializer text is separate                                           | Fixed arrays copied; identifier must be NUL terminated. Secrets remain in ordinary memory.                                                   |
| Identity plist output     | `identity_to_plist` uses `malloc`                              | Caller                       | `rppairing_plist_free`                                                         | Plaintext private key in XML; clear caller copies when appropriate.                                                                          |
| Pairing client            | `client_new` uses C++ `new` and connects transport             | Caller                       | `client_free`; failed connect deletes object                                   | Not concurrency-safe; exceptions from C++ operations are not caught at C boundary.                                                           |
| PIN callback/result       | Caller callback/user_data                                      | Borrowed during `pair_setup` | RPK copies returned C string into `std::string`                                | Callback must return valid NUL-terminated memory; may block; no cancellation.                                                                |
| Encryption-key output     | Caller buffer                                                  | Caller                       | Caller-owned                                                                   | Capacity passed in `*key_len`. Protect and clear key copy.                                                                                   |
| Tunnel/TLS state          | `tunnel_connect` creates handle/OpenSSL objects                | Caller                       | `tunnel_close` closes and deletes                                              | Destructive close; RSD/streams borrow tunnel.                                                                                                |
| SSL/CTX/socket/PSK        | `TlsPskClient`                                                 | Internal tunnel              | `disconnect` shuts down/frees SSL, frees context, closes fd, clears PSK vector | Clear is not guaranteed zeroization; errors reduced to booleans/enums.                                                                       |
| CDTunnel reader thread    | Successful `CdTunnel::connect`                                 | Tunnel                       | `close` clears run flag, disconnects, joins                                    | Must finish before destruction; `reader_running_` is atomic, but shutdown coordination with concurrent stream use is not fully synchronized. |
| RSD handle                | `rsd_connect` creates `RsdClient(CdTunnel&)`                   | Caller                       | `rsd_free`                                                                     | Borrows tunnel; free before tunnel close. Failed handshake deletes object.                                                                   |
| Service stream            | `connect_service_stream` creates `VirtualTcpStream(CdTunnel&)` | Caller                       | `service_stream_close`; failed connect deletes                                 | Borrows tunnel; close before tunnel. Destructor unregisters port.                                                                            |
| Received service plist    | `service_stream_recv_plist` uses `malloc`                      | Caller                       | C `free`, not `rppairing_plist_free`                                           | No public dedicated release API; free every successful output.                                                                               |
| TCP queues/packet vectors | C++ vectors/deques                                             | Internal stream              | RAII and close clear queues                                                    | Peer/caller data may persist until cleanup; aggregate caps incomplete.                                                                       |
| Error result              | Enum by value                                                  | Caller                       | No heap object                                                                 | Native OS/OpenSSL detail mostly collapses to enum.                                                                                           |

Minimuxer cleanup is consistent on inspected paths: `withRPClient` defers client free; `withRPTunnel` scopes RSD/tunnel
cleanup; `withRSDService` defers stream close; plist output uses libc `free`. This assumes synchronous nested closures
and no child escaping its parent scope. Misordered external use can leave dangling
references. [R02](#r02) [R05](#r05) [R06](#r06) [M01](#m01)

Several wrappers validate null handles, but not every pointer/length pair. C++ allocation, STL, and `std::stoul`
exceptions have no outer C-boundary guard. Partial initialization uses manual cleanup; complete exception safety is not
established. Calling a destructive free/close twice through the same stale pointer is invalid. No double-free was
demonstrated.

## 16. Concurrency and cancellation

| Question                          | Source evidence and answer                                                                                                                                                                                                                                |
|-----------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| Same client used concurrently?    | **Not guaranteed safe.** Sequence numbers, keys, transport and `is_paired` mutate without a client mutex.                                                                                                                                                 |
| Stream concurrent use?            | TCP stream uses a mutex/condition variable for some buffers and ACK state, but `connected_` and operations are not under one synchronization regime.                                                                                                      |
| Tunnel reader thread?             | Registry lookup copies a raw stream pointer under `streams_mutex_`, then uses it after releasing the lock. A concurrent unregister/destruction can invalidate it: a verified race window, not a reproduced use-after-free.                                |
| Tunnel close versus reader?       | `close()` clears the run flag, calls `tls_client_.disconnect()` and only then joins the reader; the reader may concurrently be in `TlsPskClient::recv` on the same SSL/fd fields. This is an unsynchronized shutdown window; runtime outcome is untested. |
| Tunnel closed while child active? | Unsafe by lifetime design: streams/RSD hold references to parent tunnel. Close/free parent after all children.                                                                                                                                            |
| Callback after shutdown?          | PIN callback is synchronous and not retained. Tunnel dispatch uses raw stream pointers; caller must keep a child alive until dispatch has stopped.                                                                                                        |
| Blocking call interrupted?        | No public cancellation token. POSIX connect/read/poll, TLS and condition waits have local timeout behavior; Swift task cancellation is not propagated into native calls.                                                                                  |
| Reinitialization/reconnect?       | Destructors close internal state, but reuse after partial pair failure is unspecified. No stress test ran.                                                                                                                                                |
| Deterministic cleanup?            | Caller cleanup is deterministic when each handle is released once, child before parent. Concurrent cleanup/cancellation is not safe by a demonstrated contract.                                                                                           |

The tunnel send mutex serializes packet writes, not every client/stream/tunnel state access. `reader_running_` is
atomic,
but `ssl_`, `fd_`, and stream state such as `connected_` are ordinary fields not consistently protected by one
synchronization regime. The pinned Minimuxer `withFFIDispatch` uses a global concurrent queue: it offloads synchronous
FFI work but does not serialize operations per gateway/handle. Normal RPK calls remain blocked by startup guards, so
this is a source-level risk for direct users or a future reachable integration, not an observed Minimuxer race. No
blanket thread-safety or cancellation guarantee should be inferred. [R02](#r02) [R05](#r05) [R06](#r06) [M01](#m01)

## 17. Errors and failure recovery

RPK propagates booleans/native enums. Pairing `Transport` maps DNS/socket/connect/read/write failures to false; callers
generally translate false to `RPPAIRING_E_CONN_FAILED`. OpenSSL handshake/read/write failures become
SSL/tunnel/connection enums. RSD maps virtual TCP/handshake failures to connection failure or timeout. Service exact
reads map to timeout; invalid plist length maps to malformed-TLV. errno, TLS alerts and protocol stage are mostly lost
before Swift sees the result.

| Stage                   | Native failure                                        | RPK result                         | Minimuxer/app boundary                    | Limitation                                                                                 |
|-------------------------|-------------------------------------------------------|------------------------------------|-------------------------------------------|--------------------------------------------------------------------------------------------|
| DNS/TCP pairing         | `getaddrinfo`, socket, poll/connect, read/write false | `RPPAIRING_E_CONN_FAILED`          | Gateway connection failure with enum code | No structured errno/host-resolution reason.                                                |
| Pair request/response   | Framing/I/O false                                     | Usually connection failure         | Wrapped operation/gateway error           | Closed-socket write can yield POSIX EPIPE internally; not returned as structured OS error. |
| Pair authentication/TLV | Error TLV, malformed key/proof                        | Verify/setup/malformed-TLV/crypto  | Generic connection/service error          | Partial state and final-response checks are weak.                                          |
| TLS/CDTunnel            | SSL connect or frame/field failure                    | SSL/tunnel/connection enum         | Gateway connection/service error          | TLS error stack not returned.                                                              |
| RSD                     | Virtual TCP, deadline, empty service map              | Connection or timeout              | Gateway service error                     | H2/XPC stage not differentiated.                                                           |
| Generic stream          | Virtual TCP, timeout or length cap                    | Connection, timeout, malformed-TLV | Gateway operation error                   | No partial byte count/recovery contract.                                                   |
| Native exception        | Allocation/string/integer exception                   | No reliable enum mapping           | May unwind across C ABI                   | No exception guard.                                                                        |

A write after peer shutdown could yield POSIX EPIPE/Broken pipe; reset/refused/EOF/timeout may also arise from sockets.
This is **Inferred** from source, not an observed RPK trace. The C boundary collapses such cases; no evidence shows the
historical byStore error was emitted by RPK.

The historical `Lockdown session failed: Socket(Os { code: 32, kind: BrokenPipe, message: "Broken pipe" })` remains
traced to the **IDevice Lockdown session** in [Minimuxer](MINIMUXER.md#19-brokenpipe-diagnostic-investigation)
and [IDevice](IDEVICE.md#19-brokenpipe-end-to-end-investigation-and-decision-tree). RPK applies to Minimuxer’s
alternative libimobiledevice RP backend, not that exact IDevice Lockdown path. Root cause remains
**unproven**. [M01](#m01) [D03](#d03)

The native gateway’s classic Lockdown and separate RP/RSD paths, including its
unresolved bootstrap blockers, are traced in the
[libimobiledevice audit](LIBIMOBILEDEVICE.md#18-remote-pairing-and-rsd-integration).
Ordinary pairing records and Remote Pairing identities remain distinct formats.

## 18. Security findings register

Severity is an engineering priority, not CVSS. Each row separates confirmed source behavior from conditional impact.
No exploit, sanitizer run, TLS negotiation, or device attack was performed.

| ID / severity / classification                                                                                                                        | Source path and call chain                                                                                                                                                                                                  | Preconditions and input control                                                                                                               | Behavior, affected property and supported impact                                                                                                                                                                                                                                                                                                   | Minimuxer reachability / current mitigation                                                                                                                                             | Confidence, action and validation                                                                                                                                                                                                                            |
|-------------------------------------------------------------------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| **RK-01 — Medium, conditional risk** (endpoint/on-path control required; normal integration is blocked) · confirmed missing peer validation           | `rppairing_pair_verify` (`src/rppairing.cpp:167–293`) receives State 2 X25519, derives key, signs only the host proof, then skips peer-proof verification. `Transport` is plain TCP (`src/rppairing_transport.cpp:23–150`). | An endpoint or on-path attacker must control/alter the pair-control exchange, and no caller-supplied authenticated route may bind the target. | No expected device key/certificate/ID is stored or compared; the encrypted peer State 2 proof is not checked. A peer-selected X25519 key can therefore become the PSK source, potentially letting that endpoint impersonate the subsequent tunnel/RSD peer. The attack path and device impact are not demonstrated.                                | RPK calls are blocked through normal Minimuxer startup. No in-library external peer-authentication layer is present; caller/route guarantees are unknown.                               | Source gap: **high confidence**; consequence: **conditional**. Bind and verify the peer identity/proof; use a synthetic substituted endpoint and then protocol-owner/device interoperability tests.                                                          |
| **RK-02 — Medium, conditional risk** (requires extreme peer MTU plus a large send; normal integration is blocked) · confirmed unsafe arithmetic/copy  | Peer response MTU: `src/rppairing_cdtunnel.cpp:20–42, 120–140` → `VirtualTcpStream::connect/send` and `send_packet` (`src/rppairing_tcp.cpp:73–130, 237–330`).                                                              | Peer supplies MTU >=65,536, and caller sends >=65,476 bytes in one stream operation; at MTU 65,536, MSS is 65,476.                            | `tcp_len` and `total_len` narrow to u16; at the boundary `total_len` wraps to zero, selects a 16,384-byte stack buffer, then copies 65,476 bytes at offset 60. This is a source-proven out-of-bounds write under those conditions, not a reproduced exploit.                                                                                       | Normal Minimuxer RPK path is blocked. If reached, AFC sends 1 MiB chunks and developer-image paths send whole images; these supply large inputs but do not remove the MTU precondition. | **High confidence in arithmetic/source path; runtime untested.** Cap MTU/MSS and use checked `size_t` arithmetic before allocation/copy; test exact boundary and adjacent values under ASan/UBSan.                                                           |
| **RK-03 — Medium** (false success needs peer-controlled replies; no exploit shown) · confirmed permissive protocol-state handling                     | Pair-verify (`src/rppairing.cpp:173–293`); pair-setup (`:297–465`).                                                                                                                                                         | A peer can return a correctly framed but unexpected/empty/malformed final response.                                                           | Pair-verify checks only ErrorResponse when optional final data happens to parse; setup only requires a framed response after State 5. Neither enforces final State 4/6 or authenticated completion before setting `is_paired`. This can mark incomplete protocol state successful; no authentication bypass is established by this behavior alone. | Pair-verify is used only after the blocked guard. Pair-setup is not called by this gateway.                                                                                             | **High confidence in control flow; impact conditional.** Require typed envelope/TLV state and authenticated final proof; test absent, truncated, wrong-state, ErrorResponse and bad-tag fixtures.                                                            |
| **RK-04 — Medium** (requires a tunnel peer; resource/wrong-dispatch impact, no OOB established) · conditional parser/resource risk                    | RSD handshake/parser (`src/rppairing_rsd.cpp:297–485`) → service lookup (`:82–123`).                                                                                                                                        | A peer controls HTTP/2 frames after tunnel setup and can keep supplying DATA.                                                                 | One 24-bit frame can allocate `0xFFFFFF` bytes; accumulated DATA is unbounded, stream IDs/END_STREAM are not enforced, and continuous frames can outlast the nominal timeout. Heuristic name/port scanning can create a false or wrong service mapping. Source supports resource exhaustion/wrong dispatch risk, not an out-of-bounds write.       | RSD is downstream of the blocked normal RP path. No parser cap/structural XPC validation is present.                                                                                    | **High confidence in source behavior; practical impact untested.** Bound frame/aggregate bytes and time; validate H2 stream state and decode typed XPC/plist; fuzz malformed/partial/mixed frames.                                                           |
| **RK-05 — Low/Medium** (wrong-port/UB impact; field unused by wrapper, no memory corruption shown) · confirmed source defect and unsafe parsing       | `RsdService` (`src/rppairing_rsd.h:21–43`) and `parse_services_plist` / `extract_service_port` (`src/rppairing_rsd.cpp:420–475`).                                                                                           | A response contains a discovered service entry or crafted port representation.                                                                | `uses_remote_xpc` is left indeterminate then copied, creating a C++ undefined-behavior condition. Binary UInt64 extraction ignores upper 32 bits; decimal port parsing narrows before the range test. Supported impact is undefined behavior/wrong port, not demonstrated memory corruption.                                                       | Normal RSD path is blocked; the C wrapper currently does not read `uses_remote_xpc`.                                                                                                    | **High confidence in source condition; runtime effect untested.** Initialize all fields; parse full-width integer and range-check before narrowing; run UBSan and boundary fixtures.                                                                         |
| **RK-06 — Low/Medium** (record access or timing oracle required; no attack demonstrated) · confirmed missing record validation / secret hygiene       | Identity parser/serializer (`src/rppairing_file.cpp:19–127`); SRP proof (`src/rppairing_srp.cpp:39–205`).                                                                                                                   | Caller supplies a malformed/substituted local pairing record; timing risk additionally requires a measurable proof-comparison oracle.         | RPK checks decoded key lengths only, permits absent identifier, does not compare the public/private pair, and uses no certificate field. It stores private bytes as plaintext plist data. SRP M2 uses `memcmp`; key material is not consistently cleansed. No key misuse or timing attack was demonstrated.                                        | `syncStart` invokes the parser, but subsequent native use is blocked by cached-UDID guard. File protection is caller-owned.                                                             | **High confidence in source limitations; exploitation unverified.** Use strict plist/schema/key-pair checks, protect record storage, constant-time compare and explicit secret zeroization; use synthetic malformed/mismatched records.                      |
| **RK-07 — Low/Medium, conditional** (malformed inputs/allocation failure; ABI consequence untested) · FFI reliability/design limitation               | Exported C++ wrappers (`src/rppairing.cpp:129–730`, `rppairing_file.cpp:48–127`) call STL allocation and unchecked `std::stoul`; pointer/length checks vary.                                                                | Malformed peer numeric fields, allocation failure, or invalid caller pointer/length pair.                                                     | C++ exceptions are not caught at the exported C boundary, and some pointer/length pairs are incompletely checked. An exception escaping into the consumer may terminate or otherwise fail at the ABI boundary; exact Swift/runtime behavior was not tested. Invalid pointers are caller misuse, not proof of a remotely exploitable bug.           | Most helpers are behind the normal-path blocker; `syncStart` uses identity parsing.                                                                                                     | **High confidence no catch boundary is present; consequence untested.** Validate pointer/length pairs and integer ranges; catch exceptions at each exported function; add synthetic malformed-input/allocation-failure ABI tests.                            |
| **RK-08 — Low** (metadata exposure; raw pair logs are opt-in and no secret print was found) · conditional logging/privacy concern                     | `LOG_DEBUG` in `src/rppairing.cpp:23–25, 170–293, 484–554`; unconditional `std::cout` in `rppairing_cdtunnel.cpp:76–145` and `rppairing_rsd.cpp:298–485`.                                                                   | Debug level >0 exposes raw pair/listener responses; ordinary tunnel/RSD use emits selected metadata regardless of debug level.                | Pair/listener response and decrypted payload logs are opt-in (`g_debug_level` defaults to 0). Tunnel handshake JSON, frame metadata, endpoint/service names and ports are logged unconditionally. No private key or PIN value was found in these statements; no logs were collected.                                                               | Minimuxer’s `setLogging` can enable RPK debug logging; normal RP path is blocked.                                                                                                       | **High confidence in source conditions; actual log retention unknown.** Redact raw payloads/stable identifiers and avoid enabling debug in release; verify only with synthetic logs.                                                                         |
| **RK-09 — Low/Medium** (only convenience API; setup still checks M2 and Minimuxer does not call it) · design limitation, not an authentication bypass | `rppairing_connect` (`src/rppairing.cpp:467–482`) and PIN selection (`:337–343`).                                                                                                                                           | Caller chooses the convenience API after any verify failure, or omits callback/returns null/empty.                                            | `connect` invokes setup after every verify error; setup uses `000000` for no callback/null/empty and accepts a nonempty callback override. Setup still checks SRP M2 and has an `awaitingUserConsent` wait; the default does not by itself bypass device consent. It may trigger unexpected setup and replace identity after M2.                   | Minimuxer calls `pair_verify` only, not `connect` or setup.                                                                                                                             | **High confidence in API behavior; user/device consequences untested.** Restrict fallback to eligible unpaired/auth states and require explicit caller policy; test that transport errors preserve records.                                                  |
| **RK-10 — Low/Medium** (source policy setters unchecked; negotiated impact unknown) · conditional risk / unresolved TLS configuration enforcement     | `TlsPskClient::connect` (`src/rppairing_tls_psk.cpp:46–119`) and PSK callback (`:23–43`).                                                                                                                                   | A protocol/cipher setter fails or the selected bundled OpenSSL behaves differently than assumed.                                              | Source attempts TLS 1.2 min/max and a two-suite list but ignores setter returns and never records the negotiated version/cipher. PSK callback uses empty identity and caller key. Successful PSK handshake authenticates possession of that PSK, not an independent device identity. Actual negotiated settings are unknown.                       | Tunnel calls follow blocked pair-verify path; no binary handshake evidence exists.                                                                                                      | **High confidence settings are attempted/unchecked; negotiation unresolved.** Check every setter, assert negotiated version/suite, and test wrong PSK, timeout and shutdown using the exact shipped binary.                                                  |
| **RK-11 — Medium, conditional** (overlapping handle use required; normal integration blocked, no UAF reproduced) · concurrency/lifetime risk          | `CdTunnel::reader_loop/close` (`src/rppairing_cdtunnel.cpp:20–42, 150–280`); stream registry (`:160–210`); Swift dispatch uses concurrent global queue.                                                                     | Caller overlaps stream destruction with reader dispatch, closes tunnel during receive, or concurrently invokes shared native handles.         | Reader releases registry lock before using a raw stream pointer; close disconnects SSL before joining the reader. These are race windows around borrowed pointer/SSL lifetimes. A use-after-free or crash was not reproduced.                                                                                                                      | `withFFIDispatch` is not per-handle serialization, but normal RPK gateway calls are blocked before native client creation.                                                              | **High confidence in unsynchronized windows; impact untested.** Add scoped serialized owners, stop/join reader before SSL destruction, synchronize registry dispatch with stream close; validate with TSan and deterministic close/dispatch stress fixtures. |

Missing X.509 verification is not a separate defect for the selected PSK mode. The issue is whether the PSK is bound to
the
intended device and whether the configured TLS policy actually negotiated; neither should be inferred from the other.
No prior finding is treated as a demonstrated
exploit. [R02](#r02) [R03](#r03) [R04](#r04) [R05](#r05) [R06](#r06) [R07](#r07)

## 19. OpenSSL dependency and provenance

| Evidence layer                | Verified                                                                                                                                                                                                                                                                                                                          | Not established                                                                                                  |
|-------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------|
| Source availability           | RPK calls OpenSSL EVP, SSL and BIO; local wrapper checkout pinned at `fdc9231384f37f053dffe058fd6dfc6c5072dae5`.                                                                                                                                                                                                                  | Does not prove consumer-linked artifact.                                                                         |
| Package version               | RPK `Package.swift` declares OpenSSL binary target release `3.6.2000`, checksum `37846a8bd302cb2443eff47f1045ab844d0cd40bf82cc6159cfad9aa5c3eff9e`.                                                                                                                                                                               | Release ZIP not downloaded; checksum not recomputed.                                                             |
| Local binary identity         | Wrapper headers report OpenSSL 3.6.2. Representative executable hashes: iOS arm64 `355ff3a21cb4eb8ef86bfba202414de1a9070b3ddf8703d03cedfcacbe9e5431`; simulator universal `a25a4fab515e6e69d4b3c0dd6d09c6d80e022759a7169dbca565593d085abeaa`; macOS universal `e705420af1b8bd3376dd50ce4f993dc958a29543778cd90800f4433056228787`. | No comparison to RPK URL/checksum.                                                                               |
| RPK final app linkage/runtime | SwiftPM RPPairing → OpenSSL; CMake links SSL/Crypto; `justfile` creates static RPK archive with OpenSSL symbols for consumer link.                                                                                                                                                                                                | No RPK archive/app built; linkage, embedding, architecture choice, symbol resolution/runtime version unverified. |

OpenSSL wrapper slices exceed RPK declarations. RPK package platforms iOS 14/macOS 11; `justfile` targets iOS
device/simulator and macOS. This does not prove tvOS, visionOS, Catalyst, watchOS or a specific OS release. No global
OpenSSL init/teardown found; per-connection SSL/CTX objects are freed by `TlsPskClient`. Thread-safety of resolved build
unverified. [R09](#r09) [R10](#r10)

## 20. Exact Minimuxer integration

The RPK C++ library and its `rppairing_client_t` API are imported only by Minimuxer
`DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift`; the IDevice gateway does not use this library. Some
unrelated Rust IDevice FFI exports also start with `rppairing_`, so the prefix alone does not identify RPK. Calls here
are synchronous within gateway helpers; Swift converts enum returns to gateway errors carrying enum code in text.
[M01](#m01)

| Swift call site                 | RPK symbols                                                                                  | State, operation, cleanup/reachability                                                                                |
|---------------------------------|----------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------|
| `setLogging`                    | `rppairing_set_debug_level`                                                                  | Sets process-global debug level.                                                                                      |
| `syncStart`                     | `rppairing_identity_from_plist`                                                              | Parses RP plist, stores identity, marks initialized, does not set cachedUDID.                                         |
| `withRPClient`                  | `client_new`, `pair_verify`, `client_free`                                                   | Runs `verifyInitialized` first; uses endpoint and identity; defers client free. Does not invoke setup/connect helper. |
| `withRPTunnel`                  | `create_tunnel_listener`, `get_encryption_key`, `tunnel_connect`, `rsd_free`, `tunnel_close` | Requests listener, copies PSK into 64-byte local buffer, opens tunnel, scopes cleanup.                                |
| `getActiveRSD`                  | `rsd_connect`                                                                                | Opens/caches RSD under current tunnel.                                                                                |
| `withRSDService`                | `rsd_get_service_port`, `connect_service_stream`, `service_stream_close`                     | Looks up service alias, opens generic stream, defers close.                                                           |
| `rsdSendPlist` / `rsdRecvPlist` | `service_stream_send_plist`, `service_stream_recv_plist`                                     | Converts plist and frees buffer with libc free.                                                                       |
| AFC/install helpers             | `service_stream_send_raw`, `service_stream_recv_exact`                                       | Swift implements AFC framing/raw reads; RPK provides transport only.                                                  |

Gateway RP path does not call identity generation/serialization, pair setup/connect, tunnel packet API or is-open API.
Service semantics live in Swift. [M01](#m01)

~~~mermaid
flowchart TD
    Start[Minimuxer start]
    PairFile[PairingFileParser parses RP record]
    Gateway[LibimobiledeviceGateway syncStart stores rpIdentity]
    Dict[Base gateway creates pairingDataDict]
    Restart[restartMuxerServer requires pairingDict UDID]
    Started[Facade start returns]
    Guard[verifyInitialized requires initialized and cachedUDID]
    UDID[syncFetchUDID also enters verifyInitialized]
    Client[withRPClient: new + pair_verify]
    Tunnel[listener + PSK + TLS/CDTunnel]
    RSD[RSD + service port + virtual stream]
    Ops[Swift service check-in and AFC/install/misagent]
    Stop[Deferred stream, RSD, tunnel, client cleanup]
    Start --> PairFile --> Gateway --> Dict --> Restart --> Started
    Started --> Guard --> Client --> Tunnel --> RSD --> Ops --> Stop
    Started --> UDID --> Guard
    Gateway -. RP branch does not populate cachedUDID .-> Guard
    PairFile -. ordinary RP plist has no UDID .-> Restart
~~~

**Reachability re-evaluation:** `MinimuxerImpl.start` calls the lib gateway’s `syncStart`, then calls
`restartMuxerServer` because `requiresUsbmuxd` is true. The core restart guard requires `pairingDataDict["UDID"]`; a
conventional RP record (`public_key`, `private_key`, `identifier`) lacks it and fails startup there. Base gateway
parsing retains the raw plist dictionary, so an RP plist augmented with `UDID` can satisfy this *first* guard; this is
not part of the ordinary record schema. `syncStart` begins with cleanup, then sets `rpIdentity` for RP but sets
`cachedUDID` only for Lockdown. `verifyInitialized` requires both initialized state and nonnull `cachedUDID`.
`withRPClient` checks it before `client_new`; `syncFetchUDID` also checks it before attempting `syncGetLockdownValue`,
so that method cannot seed the cache in RP mode. The only cache assignments are cleanup-to-nil, the Lockdown branch,
and after the guarded fetch. Thus an extra plist `UDID` can clear the proxy restart gate but does not clear the later
cached-UDID blocker. **Verified static blocker:** normal façade flow cannot reach RPK client creation from a standard
RP record, and the additional field alone does not make subsequent RP calls reachable. This is not runtime evidence.
[M01](#m01) [M02](#m02)

Even if made reachable, `withRSDService` logs check-in/service replies without validating success. No device run
occurred.

## 21. Comparison with IDevice

Both are independent RP implementations; runtime client/tunnel/RSD state is not shared. IDevice comparison is scoped;
see [IDEVICE.md §9](IDEVICE.md#9-remote-pairing-identity-active-and-passive-authentication).

| Concern                | RemotePairingKit                                                                                                                     | IDevice Rust implementation                                                                                                                                                                       | Consequence                                                                                               |
|------------------------|--------------------------------------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------|
| Record schema          | Fixed 32-byte keys, optional 64-byte identifier; substring XML scanner; no public/private correspondence check or certificate field. | Typed `RpPairingFile`, XML/binary plist parser, required identifier and valid 32-byte Ed25519 verifying key, optional `alt_irk`/`generated_by`; private/public correspondence still not compared. | IDevice parsing is more structured; neither parser alone proves record integrity or device trust.         |
| Identity generation    | OpenSSL Ed25519, UUIDv3 hostname ID; three-field serializer.                                                                         | Rust Ed25519/OsRng and UUIDv3; metadata behavior differs.                                                                                                                                         | Persistence semantics need interop tests.                                                                 |
| Pair verify            | Substring JSON/TLV; requires 32-byte peer X25519 key; does not check State 2 proof or final TLV parse/state.                         | Typed plist/TLV; requires peer X25519 key length and rejects ErrorResponse, but also does not verify a signed expected-device identity or require an explicit final state.                        | Both lack source-established expected-peer binding; RPK accepts more malformed/missing final payloads.    |
| Initial setup          | Custom SRP-3072/SHA-512; proof checked; State 6 not decrypted; placeholder info/default PIN.                                         | `idevice-srp`, typed responses and encrypted M6 validation; peer signature validation incomplete; malformed paths may panic as IDEVICE records.                                                   | Different state/error behavior; no assumed parity.                                                        |
| Crypto                 | OpenSSL EVP X25519/Ed25519/HKDF/ChaCha and OpenSSL TLS.                                                                              | Rust crypto crates and custom TLS path.                                                                                                                                                           | Both delegate primitives; no formal proof.                                                                |
| TLS-PSK                | OpenSSL source attempts TLS 1.2/two PSK suites; setter returns and negotiated suite are unchecked.                                   | Selected FFI path uses a separate handwritten TLS 1.2 PSK implementation; an optional OpenSSL helper exists separately.                                                                           | Both use PSK; no expected-device binding or runtime comparison is established here.                       |
| Tunnel                 | Background reader and hand-coded virtual IPv6/TCP.                                                                                   | Independent Rust tunnel provider/adapter.                                                                                                                                                         | Handles/state not interchangeable.                                                                        |
| RSD                    | In-tree HTTP/2 + RemoteXPC handshake + heuristic scan.                                                                               | Rust `RemoteXpcClient` and structured plist/service entries.                                                                                                                                      | RPK parser less structured; neither source proves OS compatibility.                                       |
| Service layer          | Generic streams; Minimuxer implements protocols above.                                                                               | Rust RSD/service traits/clients; Minimuxer calls IDevice FFI services.                                                                                                                            | Different layering/integration cost.                                                                      |
| Error/ownership        | C enums, C++ opaque handles borrowing tunnel, no C cancellation.                                                                     | Rust Result/async internals plus FFI handles; some blocking FFI remains.                                                                                                                          | Rust types help internally, not all FFI risks.                                                            |
| Threading/cancellation | No client serialization; reader thread/raw pointer dispatch; no cancellation arg.                                                    | Async core with Tokio; depends on FFI boundary.                                                                                                                                                   | Neither gets blanket guarantees from language alone.                                                      |
| Minimuxer              | Optional lib branch; ordinary RP record fails restart UDID gate, and cached-UDID guard remains even if that field is added.          | Default backend with native RP tunnel/RSD adapter.                                                                                                                                                | RPK is not required to explain the default RP path; static source reachability is not runtime acceptance. |
| Platform               | Manifest iOS 14/macOS 11; recipe emits those; README claims wider.                                                                   | Rust/FFI integrated through Minimuxer Apple binary target; runtime matrix unverified.                                                                                                             | Package declarations are not device support proof.                                                        |

Differences mostly affect integration reliability/testing, not proven crypto superiority. RPK C surface may fit a C
gateway, but ownership/parser contracts need wrappers. IDevice structured Rust/async internals do not remove its peer
identity question. [R02](#r02) [R07](#r07) [D01](#d01) [D02](#d02)

## 22. SideStore execution relevance

Pinned SideStore normally selects IDevice through Minimuxer. RPK is in the optional libimobiledevice backend’s RP
branch. The operation path is SideStore → Minimuxer façade → selected gateway; it is not directly SideStore → RPK. The
lib branch is in the package graph, but bootstrap blockers mean it is not evidence of working SideStore
RP. [M01](#m01) [M02](#m02)

RPK is device-service transport, not Apple account/signing implementation. It does not create signed IPAs, request
profiles or authorize certificates. Its generic stream is below AFC/Installation Proxy/Misagent/Lockdown operations
implemented by Minimuxer. Tunnel success does not prove installation or profile refresh.

LocalDevVPN remains a separate external route/connectivity app; RPK implements device Remote Pairing/tunnel protocol. It
neither embeds nor invokes the VPN app. Historical BrokenPipe is the distinct IDevice Lockdown path in
[IDEVICE.md](IDEVICE.md#19-brokenpipe-end-to-end-investigation-and-decision-tree), with root cause still unknown.
[M01](#m01) [M02](#m02) [D03](#d03)

## 23. Compatibility matrix

| Combination                             | Source status                                         | Minimuxer reachability                                            | Runtime/platform evidence                                              |
|-----------------------------------------|-------------------------------------------------------|-------------------------------------------------------------------|------------------------------------------------------------------------|
| RPK + iOS device                        | Swift package iOS 14; recipe device arm64             | Optional lib backend; RP path statically blocked in normal façade | Build, exports, OS versions and device behavior unverified.            |
| RPK + iOS Simulator                     | Recipe declares arm64/x86_64 simulator slices         | Same integration; no simulator RP acceptance evidence             | Build/run unverified.                                                  |
| RPK + macOS                             | Swift package macOS 11; recipe arm64/x86_64           | No validated Minimuxer RP workflow shown                          | Build/run unverified.                                                  |
| RPK + tvOS/visionOS                     | README claims; manifest/recipe do not declare         | No supported Minimuxer path established                           | Unverified; unsupported by inspected build declaration.                |
| IDevice + Lockdown                      | Native source and gateway implemented                 | Default backend; direct Lockdown path                             | Actual session/device behavior runtime-dependent.                      |
| IDevice + Remote Pairing                | Independent Rust source and Minimuxer FFI implemented | Default backend can select RP                                     | Pairing/tunnel/service compatibility unverified here.                  |
| libimobiledevice + Lockdown             | Gateway and package linkage present                   | Optional backend                                                  | Source implemented; binary/runtime behavior unverified.                |
| libimobiledevice + Remote Pairing / RPK | Alternate code present                                | **Blocked** at normal RP startup by UDID dictionary/cache guards  | Not operational through normal façade by static control-flow evidence. |
| Lockdown pairing record                 | Certificate/HostID/SystemBUID schema                  | Used by Lockdown backend                                          | Not interchangeable with RP key record.                                |
| Remote Pairing record                   | Public/private/identifier key record                  | IDevice and lib gateway use separate parsers/stacks               | Parsing is not trust proof.                                            |
| Local VPN + either backend              | External route supplies network connectivity          | Route setup outside RPK                                           | Device/service route requires separate validation.                     |
| Remote server + either backend          | Explicit endpoint in Minimuxer                        | Gateway may use configured endpoint                               | Not an RPK signing/server feature; route/service ports unverified.     |

README says iOS 17+ and other Apple platforms, while manifest/recipe establish narrower build declarations. Neither
source comment nor XCFramework slice proves execution support.

## 24. byStore architecture recommendations

**Recommendation: exclude RPK from the minimal initial implementation; retain it as a possible optional backend only
after a concrete requirement and remediation/validation.** It is not needed for the selected default IDevice path, and
this pinned Minimuxer RPK path is statically blocked at startup. Making it required adds C++/OpenSSL/native TCP/RSD
surface without a proven functional path. This is an architectural recommendation based on the selected backend, static
bootstrap blockers, unresolved peer-identity binding, native lifetime complexity and absent device acceptance; it is
not proof that RPK could never be made to work.

If a later capability requires RPK:

- Put transport behind a narrow backend protocol and select one backend explicitly. Do not instantiate both for
  theoretical completeness.
- Model record format, expected device identity, pairing authentication, endpoint reachability, trust/readiness and
  service readiness separately. A parsed record is not trusted-device state.
- Keep Lockdown and Remote Pairing as separate protocols/types; do not guess type by filename or permissive fallback.
- Wrap handles in scoped owners that enforce stream/RSD-before-tunnel-before-client teardown. Serialize shared native
  handles unless concurrency is demonstrated. Propagate cancellation or expose bounded native deadlines.
- Expose installation (AFC transfer + Installation Proxy) separately from profile-only refresh (Misagent). Generic RSD
  stream is not a capability.
- Return typed failure stage without logging record bytes, PINs, keys, tokens or personal identifiers. Separate auth
  rejection, timeout and service absence.
- Require bounded peer-controlled lengths/MTU/ports, checked packet arithmetic, strict protocol-state/RSD parsing,
  expected-peer authentication and deterministic cleanup before enabling RPK. Verify the negotiated TLS version and
  cipher rather than assuming unchecked setters took effect.
- Repair or bypass the pinned Minimuxer cached-UDID bootstrap through a supported, reviewed path before claiming the
  backend is reachable.
- Test parser/auth failures with synthetic peers first, then pairing, tunnel, RSD, service check-in and install/refresh
  on supported physical devices. Keep LocalDevVPN external.

Choose a backend based on tests for required install and profile-refresh operations, not source breadth. Do not expose
unsupported backend selection in user settings.

## 25. Future validation matrix

Plan only; none of these tests ran. User enters credentials only in the app; never persist credentials or raw pairing
records.

| Priority / test                     | Objective                                                                                      | Environment / evidence                                 | Acceptance criteria                                                                              | Risk / device or credential                |
|-------------------------------------|------------------------------------------------------------------------------------------------|--------------------------------------------------------|--------------------------------------------------------------------------------------------------|--------------------------------------------|
| P0: Header/ABI/export               | Compile minimal C and Swift client; compare archive exports to 26 declarations                 | Reproducible artifact, compiler/link logs, symbol list | Intended symbols/layouts resolve; exports match                                                  | Native build; no credential/device         |
| P0: Binary provenance               | Compare resolved OpenSSL archive checksum and local wrapper files                              | Exact artifact, checksums, per-slice hashes, SBOM      | Checksum matches; selected version/slice recorded                                                | Download artifact; no credential/device    |
| P0: Architecture/linkage/deployment | Inspect slices and final consumer linkage                                                      | Apple SDK/Xcode, `lipo`/`otool`/link map               | Correct architecture/OpenSSL resolution and deployment targets                                   | Build environment; no credential/device    |
| P0: Identity parser                 | XML/binary, duplicate/missing fields, malformed base64/length, unterminated ID, mismatched key | Unit fixtures, fuzz and sanitizers                     | Strict bounded schema/key consistency; invalid input fails closed                                | Synthetic keys only                        |
| P0: Pair-auth rejection             | Wrong peer key/signature, malformed final state, empty response, replay/state                  | Fake peer protocol fixtures                            | Unexpected identity/state/proof fails before tunnel; no unsafe setup fallback                    | Synthetic fixture                          |
| P0: MTU/packet bounds               | Boundary MTU, payload and conversion cases                                                     | ASan/UBSan fuzz/unit harness                           | Checked lengths; no overflow/OOB                                                                 | No credential/device                       |
| P1: TLS tunnel                      | PSK suites, failed handshake, EOF, timeout, shutdown/backpressure                              | Device-compatible test server                          | Correct staged error, deadline and close; wrong PSK rejected                                     | Synthetic PSK                              |
| P1: RSD parser                      | H2 stream IDs, partial/large frames, invalid XPC, ambiguous services                           | Fuzz peer and sanitized fixtures                       | Strict frame bounds/typed entries; no wrong-port result                                          | Sanitized fixture                          |
| P1: Service checks                  | Check-in accept/reject for Lockdown, AFC, InstProxy, Misagent                                  | Fake services then isolated device                     | Semantic failures never report success                                                           | No account for fakes                       |
| P1: Ownership/repeats               | Fail at each construction step, repeated create/close, child-parent order                      | ASan/LSan and scoped Swift owner                       | No leak/UAF/double-close or stale paired state                                                   | No credential/device                       |
| P1: Concurrency/cancel              | Parallel calls, close during read/dispatch, Swift task cancellation                            | TSan and deterministic peer                            | Serialization or safe concurrency proven; bounded cancellation                                   | No credential/device                       |
| P1: Error mapping                   | Refused/reset/EPIPE/EOF/timeouts/auth/malformed reply                                          | Fake peer and gateway tests                            | Stage survives C→Swift→app without secret logging                                                | No credential/device                       |
| P2: Real-device RP                  | Existing-record verify, tunnel, RSD and required services                                      | Supported iPhone/iPad/OS matrix                        | Expected-device binding, service checks and cleanup pass                                         | Physical device and user pairing consent   |
| P2: Install vs refresh              | Test distinct operations per enabled backend                                                   | Test device, test IPA/profile and test account         | Install proves transfer+instproxy; refresh proves profile operation without app transfer/signing | Physical device and Apple test credentials |
| P2: LocalDevVPN route               | Check external route and endpoint independently                                                | User-configured VPN, route diagnostics, test device    | Device and all service endpoints demonstrably reachable                                          | Physical device/VPN setup                  |

No test should use live personal pairing files, log raw keys/PINs or infer compatibility from a handshake alone.

## 26. Known limitations and unresolved questions

1. No RPK build, CMake/just/CI execution, ABI enumeration, consumer link, sanitizer, protocol fixture or physical-device
   test was performed.
2. CMake omits RSD/TCP sources and may fail to link; Apple justfile glob includes both. Outcome untested.
3. Release OpenSSL checksum/bytes were not independently verified; local wrapper does not prove final app
   linkage/runtime identity.
4. README platform claims exceed manifest/recipe declarations; OS-family/minimum-version compatibility remains unknown.
5. Pair-verify peer identity, transcript binding and final pair-setup confirmation need protocol-owner review and
   isolated interop tests.
6. RSD heuristic parser needs comparison against sanitized device traces and strict frame constraints.
7. Peer-controlled MTU reaches 16-bit packet length math; exploitability depends on connection/auth conditions and was
   not tested.
8. RPK/OpenSSL licensing and notices require dependency/legal review; this audit makes no distribution determination.
9. Minimuxer lib RP bootstrap blockers remain; this document neither changes nor bypasses them.
10. Historical BrokenPipe cause remains unproven and belongs to a separate IDevice Lockdown path.

## 27. Source reference index

Links pin the commits listed in §1. Paths and supplied line anchors were checked against local pinned checkouts.

| ID                  | Source evidence                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    |
|---------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| <a id="r01"></a>R01 | [Public C API](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/include/rppairing/rppairing.h#L20-L115), [types/layouts](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/include/rppairing/rppairing_types.h#L20-L89), [identity header](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/include/rppairing/rppairing_file.h#L18-L28).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 |
| <a id="r02"></a>R02 | [C ABI state/client/pairing](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing.cpp#L27-L295), [setup/fallback](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing.cpp#L297-L482), [listener/tunnel/RSD/streams](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing.cpp#L484-L730).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 |
| <a id="r03"></a>R03 | [Identity plist parse/serialization](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing_file.cpp#L19-L127).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| <a id="r04"></a>R04 | [Crypto](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing_crypto.cpp#L25-L335), [SRP](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing_srp.cpp#L39-L205), [TLV8](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing_tlv8.cpp#L14-L75), [OPACK](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing_opack.cpp#L33-L260).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| <a id="r05"></a>R05 | [OpenSSL TLS-PSK](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing_tls_psk.cpp#L46-L215), [CDTunnel](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing_cdtunnel.cpp#L44-L230).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        |
| <a id="r06"></a>R06 | [TCP packet building/state](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing_tcp.cpp#L25-L135), [connect/send/receive/close](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing_tcp.cpp#L237-L395), [private state](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing_tcp.h#L23-L87).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            |
| <a id="r07"></a>R07 | [RSD service/lookup](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing_rsd.cpp#L82-L123), [H2/RemoteXPC/parser](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing_rsd.cpp#L297-L485), [service struct](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing_rsd.h#L21-L43).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         |
| <a id="r08"></a>R08 | [Pair transport framing](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing_transport.cpp#L23-L150), [CLI](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/tools/rppairing_cli.cpp), [mock TCP scenarios](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/tools/test_tcp.cpp), [CI](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/.github/workflows/ci.yml).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| <a id="r09"></a>R09 | [SwiftPM](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/Package.swift#L1-L56), [CMake](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/CMakeLists.txt#L1-L42), [Apple build recipe](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/justfile#L10-L76), [README](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/README.md), [license](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/LICENSE).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                |
| <a id="r10"></a>R10 | [OpenSSL wrapper manifest](https://github.com/krzyzanowskim/OpenSSL/blob/fdc9231384f37f053dffe058fd6dfc6c5072dae5/Package.swift), [RPK binary target/checksum](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/Package.swift#L21-L32). Local XCFramework metadata/binaries were inspected; RPK release ZIP not fetched.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| <a id="r11"></a>R11 | [Error enum/layout](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/include/rppairing/rppairing_types.h#L20-L89), [C declarations](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/include/rppairing/rppairing.h#L20-L115).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    |
| <a id="r12"></a>R12 | [Crypto](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing_crypto.h), [SRP](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing_srp.h), [TLV8](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing_tlv8.h), [OPACK](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing_opack.h), [pair transport](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing_transport.h), [TLS-PSK](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing_tls_psk.h), [CDTunnel](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing_cdtunnel.h), [TCP](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing_tcp.h), and [RSD](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/src/rppairing_rsd.h) private interface headers. |
| <a id="m01"></a>M01 | [Gateway wrappers/cleanup](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L70-L320), [RP parsing/start/service callers](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L375-L425), [raw service calls](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift#L758-L854).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         |
| <a id="m02"></a>M02 | [usbmux restart UDID requirement](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerImpl.swift#L264-L280), [start path](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerImpl.swift#L300-L330), [pairing dictionary](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/BaseDeviceGateway.swift#L14-L30).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 |
| <a id="d01"></a>D01 | [IDevice RP record](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/idevice/src/remote_pairing/rp_pairing_file.rs#L1-L181), [pair verify/setup](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/idevice/src/remote_pairing/mod.rs#L47-L340).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 |
| <a id="d02"></a>D02 | [IDevice tunnel](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/idevice/src/remote_pairing/tunnel.rs), [structured RSD](https://github.com/SideStore/idevice/blob/3e55c8486b2057e40c1f74aaaa1155c82341cf76/idevice/src/services/rsd.rs).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       |
| <a id="d03"></a>D03 | Existing [Minimuxer BrokenPipe trace](MINIMUXER.md#19-brokenpipe-diagnostic-investigation) and [IDevice Lockdown trace](IDEVICE.md#19-brokenpipe-end-to-end-investigation-and-decision-tree); cause unresolved.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    |
| <a id="s01"></a>S01 | SideStore operation/backend boundary is documented in [SIDESTORE.md](SIDESTORE.md) and [MINIMUXER.md](MINIMUXER.md); RPK is not default IDevice path.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |

## 28. Final audit validation record

The independent pass is documentation-only. It rechecked the pinned RPK, Minimuxer, IDevice and wrapper source paths;
the 26 public declarations and source definitions; ownership/error paths; all high-priority security and integration
claims; and the consistency of the 28 numbered sections. All 34 anchored GitHub source links in this audit were checked
against local pinned paths and line counts. Local Markdown targets/fragments in both changed documents had zero
unresolved links. `/ref/` remains ignored and reference worktrees remain clean at the listed revisions. Tracked edits
passed `git diff --check`; the untracked RPK document also passed a trailing-whitespace/final-newline scan.
Five Mermaid blocks have matching fences and were reviewed for source consistency, not rendered. No build, binary symbol
inspection, automated test, protocol fixture, network operation, authentication, pairing or device/runtime validation
was performed.

### Independent Second-Pass Validation

| Finding                                        | Previous conclusion                                                                | Second-pass result                                                                                                                                                                                                                                                                             | Evidence                                                                                                                  | Confidence                                             | Action                                                                                                              |
|------------------------------------------------|------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------------------|--------------------------------------------------------|---------------------------------------------------------------------------------------------------------------------|
| Identity record and key checks                 | Parser checks fixed-size keys; correspondence and device trust absent.             | **Refined** — RPK checks lengths only; no key-pair check or certificate field. IDevice validates public-key encoding but also does not compare it with the private-derived key.                                                                                                                | RPK `rppairing_file.cpp:19–127`; IDevice `rp_pairing_file.rs:88–145`; [R03](#r03) [D01](#d01)                             | High for source; storage threat depends on caller      | Strict schema; derive/compare public key; protect record storage.                                                   |
| Pair-verify expected-peer authentication       | RPK does not verify expected peer signature/key binding.                           | **Refined** — exact omitted checks are peer State 2 proof decryption/signature validation and comparison to an expected device identity. The pair-control socket is plain TCP; impact requires attacker-controlled route/endpoint without caller-added authentication. No attack demonstrated. | RPK `rppairing.cpp:167–293`; `rppairing_transport.cpp:23–150`; [R02](#r02) [R08](#r08)                                    | High for missing checks; impact conditional            | Bind transcript to a trusted expected peer and test substituted endpoints.                                          |
| Pair-verify final response                     | Empty/malformed final payload can be accepted.                                     | **Confirmed** — a framed response is required, but missing data or ignored Base64/TLV failure can still set `is_paired`; State 4 is not enforced.                                                                                                                                              | RPK `rppairing.cpp:277–293`; [R02](#r02)                                                                                  | High source confidence; consequence untested           | Require typed envelope, expected state and authenticated confirmation.                                              |
| Pair-setup M2, PIN, final State 6              | Default `000000`; final response weakly validated.                                 | **Refined** — M2 is checked and authenticates knowledge of the PIN-derived SRP secret. Default applies only when callback is absent/null/empty; nonempty value overrides. Identity/session state changes after M2 before final confirmation. No bypass demonstrated.                           | RPK `rppairing.cpp:297–465`; `rppairing_srp.cpp:39–205`; [R02](#r02) [R04](#r04)                                          | High source confidence                                 | Validate all state transitions and final AEAD proof; restrict fallback policy and preserve old identity on failure. |
| TLS-PSK authentication                         | Successful PSK handshake does not independently prove expected device identity.    | **Refined** — it proves possession of the supplied PSK under the negotiated PSK suite; this PSK comes from an unbound X25519 exchange. TLS 1.2/cipher setters are unchecked, so actual negotiated policy is unknown.                                                                           | `rppairing_tls_psk.cpp:23–119`; [R05](#r05) [R10](#r10)                                                                   | High for source; negotiation unresolved                | Check setters and negotiated suite; bind PSK derivation to expected peer identity and verify wrong-PSK rejection.   |
| MTU-derived packet sizing                      | Peer MTU can wrap 16-bit packet lengths.                                           | **Refined** — at MTU 65,536, MSS is 65,476; a >=65,476-byte chunk makes `total_len` wrap to zero and copies beyond the 16 KiB stack buffer. This is a source-proven conditional OOB write, not a runtime exploit.                                                                              | `rppairing_cdtunnel.cpp:20–42,120–140`; `rppairing_tcp.cpp:73–130,237–330`; [R05](#r05) [R06](#r06)                       | High source confidence; reachability conditional       | Bound MTU/MSS; checked arithmetic; sanitizer boundary fixtures.                                                     |
| RSD H2/RemoteXPC parser                        | Large peer frames, unbounded DATA accumulation and heuristic service extraction.   | **Refined** — maximum single frame is `0xFFFFFF`; stream IDs/END_STREAM are ignored, aggregate data is uncapped, partial headers can desynchronize, and continuous frames can exceed nominal timeout. No RSD OOB write established.                                                            | `rppairing_rsd.cpp:297–485`; [R07](#r07)                                                                                  | High source confidence; impact untested                | Bound frame/aggregate/time and decode/validate typed protocol structures.                                           |
| RSD field initialization and ports             | Indeterminate `uses_remote_xpc` and narrowed port parsing.                         | **Confirmed** — parser copies an entry with an uninitialized bool; binary parsing ignores upper port bits and decimal parsing narrows before range validation. No memory-corruption impact established.                                                                                        | `rppairing_rsd.h:21–43`; `rppairing_rsd.cpp:420–475`; [R07](#r07)                                                         | High source confidence; runtime effect untested        | Initialize all fields; parse full-width ports and range-check before narrowing.                                     |
| Public C API ownership                         | 26 declarations and implementations, caller-managed opaque handles/buffers.        | **Confirmed** — exact 26-entry declaration/definition and per-interface ownership/error crosswalk added; compiled exports remain unverified.                                                                                                                                                   | Public headers [R01](#r01); source [R02](#r02) [R03](#r03)                                                                | High for source declarations/definitions               | Inspect exports and exercise failure cleanup in a future ABI harness.                                               |
| Native concurrency/cancellation                | Shared handles are not generally thread-safe; reader stores borrowed pointers.     | **Refined** — confirmed unsynchronized registry lifetime window and close-before-reader-join TLS window; no UAF/crash reproduced. Minimuxer dispatch queue is concurrent, not per-handle serialization.                                                                                        | `rppairing_cdtunnel.cpp:20–42,150–280`; `FFIDispatcher.swift`; [R05](#r05) [R06](#r06) [M01](#m01)                        | High for source windows; runtime outcome untested      | Serialize owners; join reader before SSL destruction; TSan/stress fixtures.                                         |
| Minimuxer RP blockers                          | Normal façade RP flow statically blocked by UDID/cache guards.                     | **Refined** — conventional three-key record fails the proxy restart guard. An extra `UDID` can pass that gate, but cleanup plus RP `syncStart` still leaves `cachedUDID` nil; `syncFetchUDID` checks the same guard before querying.                                                           | `LibimobiledeviceGateway.swift:110–115,134–168,375–425`; `MinimuxerImpl.swift:264–330`; [M01](#m01) [M02](#m02)           | High source confidence; no runtime claim               | Repair through a supported bootstrap path before calling backend reachable.                                         |
| Logging exposure                               | Raw pair/listener payloads and identifiers may be logged.                          | **Corrected** — those `LOG_DEBUG` statements require debug level >0 (default 0); CDTunnel JSON and RSD frame/service metadata are unconditional. No private key/PIN print found.                                                                                                               | `rppairing.cpp:23–25,170–293,484–554`; `rppairing_cdtunnel.cpp`; `rppairing_rsd.cpp`; [R02](#r02) [R05](#r05) [R07](#r07) | High for source gating; retained logs unknown          | Redact payloads/identifiers and keep debug disabled in release.                                                     |
| IDevice comparison                             | IDevice uses more structured parsing but does not prove expected-peer auth.        | **Refined** — typed parsing is stricter and IDevice validates public-key encoding; existing-record verify still lacks source-established peer signature/key binding and explicit final-state validation. No functional/security parity claimed.                                                | IDevice `rp_pairing_file.rs`, `remote_pairing/mod.rs`, `services/rsd.rs`; [D01](#d01) [D02](#d02)                         | High for inspected code; runtime compatibility unknown | Keep comparison capability-specific; test each implementation independently.                                        |
| Artifact, exports and negotiated runtime       | OpenSSL release bytes, RPK linkage, symbols and actual negotiation not verified.   | **Unresolved** — local wrapper metadata is not the RPK release archive; no RPK binary or TLS session was inspected.                                                                                                                                                                            | Package/provenance record §19; [R01](#r01) [R09](#r09) [R10](#r10)                                                        | Unresolved without artifact/build                      | Verify exact shipped archive, checksum, exports, link map and negotiated TLS settings later.                        |
| Protocol/external trust and device feasibility | Source gap is verified; exploitability/protocol guarantee/device behavior unknown. | **Unresolved** — this review cannot establish whether the intended RP protocol or caller route supplies an independent peer-authentication guarantee, nor whether the conditional attack path works against a real device.                                                                     | RPK and IDevice sources [R02](#r02) [R08](#r08) [D01](#d01) [D02](#d02)                                                   | Unresolved without protocol-owner and device evidence  | Review protocol specification/owner guidance, then use synthetic peers and an authorized device matrix.             |

Status count across these 15 second-pass conclusions: **3 Confirmed, 9 Refined, 1 Corrected, 0 Retracted, 2
Unresolved**. Source-level confidence does not promote any conditional consequence to an observed exploit or establish
device compatibility.
