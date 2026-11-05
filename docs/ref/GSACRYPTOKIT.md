# GSACryptoKit source, cryptography, and integration audit

- **Audit type:** static source and test inspection
- **Primary revision:** eae2590eaf17fe98ce9c76b3ec2bd42b780eb123
- **Verdict:** AUDIT ACCEPTED WITH OPEN VALIDATION GATES
- **Evidence labels:** Confirmed, Inferred, Not found, Unresolved, Proposed

## 1. Executive summary

**Confirmed:** At the inspected pin, GSACryptoKit is a small Swift package containing a custom arbitrary-precision
unsigned integer implementation, a stateful SRP client, and wrappers for SHA-256, HMAC-SHA256, PBKDF2-HMAC-SHA256,
AES-CBC decryption, and AES-GCM decryption. It does not acquire Anisette, send Apple requests, implement 2FA, create
Developer Portal sessions, or decide whether a session remains
valid. [Package.swift](../../ref/sources/GSACryptoKit/Package.swift#L21-L57), [BigUInt.swift](../../ref/sources/GSACryptoKit/Sources/BigUInt.swift#L12-L35), [SRPClient.swift](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L12-L150), [CryptoUtilities.swift](../../ref/sources/GSACryptoKit/Sources/CryptoUtilities.swift#L13-L108)

SideSign owns the Apple protocol: account normalization, GrandSlam requests, password preprocessing, SRP API ordering,
M2 verification, encrypted payload parsing, 2FA, app-token requests, and account lookup. SideStore owns app sign-in and
later account/session
operations. [SideSign Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L18-L46), [SideSign Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L48-L167), [SIDESTORE.md §8](SIDESTORE.md#8-apple-authentication)

SideSign verifies M2 before retrieving the SRP key. GSACryptoKit itself does not enforce that ordering: sessionKey
returns stored K whether or not verifyServerProof was called. **Inferred risk:** another consumer could accidentally
accept an unverified
exchange. [SRPClient.swift](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L118-L149), [SideSign Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L139-L167)

Source-confirmed concerns include custom variable-time big-integer exponentiation, no upper bound on server-supplied
PBKDF2 rounds, no explicit length cap on server B, no constant-time M2 comparison guarantee in this source, no explicit
secret clearing, and a verbose SideSign log that prints the decrypted IDMS token. None of these observations alone
demonstrates a remote
exploit. [BigUInt.swift](../../ref/sources/GSACryptoKit/Sources/BigUInt.swift#L363-L380), [CryptoUtilities.swift](../../ref/sources/GSACryptoKit/Sources/CryptoUtilities.swift#L34-L68), [SRPClient.swift](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L142-L149), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L69-L105), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L175-L191)

**Proposed:** Put the selected implementation behind a small byStore-owned authentication boundary and initially reuse
SideSign for the Apple protocol. Keep UI, Anisette, session policy, certificates, signing, installation, and refresh
outside SRP.

## 2. Scope and methodology

This audit inspected the required byStore references, GSACryptoKit manifest/source/tests/license, SideSign
authentication and CLI consumers, pinned swift-crypto and swift-asn1 graph/source identifiers, and the corresponding
SideStore/AltSideStore authentication paths. Claims cite inspected source rather than README
prose. [REF.md](../REF.md), [SIDESTORE.md](SIDESTORE.md), [SIDESIGN.md](SIDESIGN.md), [ANISSETTEKIT.md](ANISSETTEKIT.md), [CODESIGNKIT.md](CODESIGNKIT.md)

**Not performed:** no tests, builds, live Apple authentication, Anisette request, Developer Portal request, device
action, binary download, or credential access. Test status describes test source
only. [GSACryptoKit SRPClientTests.swift](../../ref/sources/GSACryptoKit/Tests/SRPClientTests.swift), [GSACryptoKit CryptoUtilitiesTests.swift](../../ref/sources/GSACryptoKit/Tests/CryptoUtilitiesTests.swift)

## 3. Source revisions and integrity

| Repository                   | Observed revision                        | Integrity                                                             |
|------------------------------|------------------------------------------|-----------------------------------------------------------------------|
| GSACryptoKit                 | eae2590eaf17fe98ce9c76b3ec2bd42b780eb123 | Expected pin; clean at inspection.                                    |
| SideStore                    | cd260851ae99bf1fc946b123db24e89c8cd21dc6 | Expected pin; clean at inspection.                                    |
| SideStore nested SideSign    | 752d1ef602aa792a432ffa1e71646dc1ecf7363c | Expected pin; clean at inspection.                                    |
| AltSideStore                 | b71105e804ee3184ed840be27d7664a327cb989e | Expected pin; clean at inspection.                                    |
| AltSideStore nested SideSign | 752d1ef602aa792a432ffa1e71646dc1ecf7363c | Same SideSign pin as SideStore.                                       |
| AnisetteKit                  | db8b41022697b6c19be8a5f01a1ce834145a2a26 | Expected pin; clean at inspection.                                    |
| swift-crypto                 | bb4ba815dab96d4edc1e0b86d7b9acf9ff973a84 | Lockfile pin; local source checkout matched and was clean.            |
| swift-asn1                   | 9f542610331815e29cc3821d3b6f488db8715517 | Transitive lockfile pin; local source checkout matched and was clean. |

SideStore and AltSideStore both pin the same SideSign
commit. [GSACryptoKit Package.resolved](../../ref/sources/GSACryptoKit/Package.resolved#L1-L23), [SideSign Package.swift](../../ref/SideStore/Dependencies/SideSign/Package.swift#L32-L76)

## 4. Repository architecture

The package is limited to SRP state/arithmetic and crypto utility wrappers. It contains no transport, account, Anisette,
callback, session-storage, certificate, signing, or installation
API. [GSACryptoKit source tree](../../ref/sources/GSACryptoKit/Sources/), [SRPClient.swift](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L12-L150), [CryptoUtilities.swift](../../ref/sources/GSACryptoKit/Sources/CryptoUtilities.swift#L13-L108)

| Layer                                       | Source-visible responsibility                                                                                               |
|---------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------|
| Anisette provider / AnisetteKit integration | Supplies authentication metadata; SideStore obtains it before calling SideSign.                                             |
| SideSign                                    | Apple GSA requests, password preprocessing, proof ordering, decryption/parsing, 2FA, app-token requests and account lookup. |
| GSACryptoKit                                | SRP arithmetic/state and listed crypto operations.                                                                          |
| SideStore                                   | User interaction, account/session orchestration and later certificate/device/sign/install/refresh workflows.                |
| Apple services                              | Remote GSA, 2FA, token and Developer Portal responses; not contacted in this audit.                                         |

Sources: [SideStore SignInOperation.swift](../../ref/SideStore/SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift#L65-L67), [SideStore SignInOperation.swift](../../ref/SideStore/SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift#L145-L171), [ANISSETTEKIT.md §14–16](ANISSETTEKIT.md#14-gsacryptokit-relationship)

## 5. Package and dependency graph

GSACryptoKit uses Swift tools 5.9; declares minimum iOS 14, macOS 11, tvOS 14, watchOS 7 and visionOS 1; and has a
runtime target depending on swift-crypto products Crypto and CryptoExtras. swift-crypto is exact-pinned to 4.3.1.
OpenSSL 3.6.2000 is declared only as a Darwin test-target binary
dependency. [Package.swift](../../ref/sources/GSACryptoKit/Package.swift#L1-L57)

SideSign directly depends on GSACryptoKit and swift-crypto, plus CodeSignKit, AnisetteKit and libdeflate. SideSign and
its CLI target include
GSACryptoKit. [SideSign Package.swift](../../ref/SideStore/Dependencies/SideSign/Package.swift#L32-L76)

**Confirmed README discrepancy:** README calls the package “pure Swift” and documents getClientEphemeralA and
computeSessionKey APIs, while the source exposes startAuthentication, processChallenge, verifyServerProof and
sessionKey. README also says init generates ephemerals; source generates them in startAuthentication. Source and
manifest are authoritative
here. [README.md](../../ref/sources/GSACryptoKit/README.md#L1-L33), [README.md](../../ref/sources/GSACryptoKit/README.md#L60-L90), [SRPClient.swift](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L43-L70)

## 6. Public API inventory

| Public symbol                                            | Responsibility / inputs / outputs                           | Errors and state                                                         | Consumer and byStore need                                                             |
|----------------------------------------------------------|-------------------------------------------------------------|--------------------------------------------------------------------------|---------------------------------------------------------------------------------------|
| SRPClient and init?()                                    | Initializes fixed group parameters.                         | Optional signature has no nil-return branch; N hex is force-unwrapped.   | SideSign creates one per authenticate call; direct access only if bypassing SideSign. |
| GroupSize                                                | Static 256-byte group width.                                | No error.                                                                | No SideSign call found; test uses it.                                                 |
| exchangeSize()                                           | Returns group width.                                        | Nonoptional Int.                                                         | No SideSign call found; test uses it.                                                 |
| startAuthentication()                                    | Generates/stores a and A, returns padded A.                 | Optional Data; mutates client.                                           | SideSign sends A in GSA init.                                                         |
| processChallenge(username,password,salt,serverPublicKey) | Computes u, x, v, base, exponent, S, K, M1 and expected M2. | Optional M1; nil for missing start state, B mod N=0 or u=0; stores K/M2. | SideSign passes normalized username and PBKDF output.                                 |
| verifyServerProof(_:)                                    | Compares supplied proof with expected M2.                   | Bool; uses Data equality, with no constant-time guarantee in source.     | SideSign requires this before reading K.                                              |
| sessionKey()                                             | Returns stored K.                                           | Optional Data; no proof-verification gate.                               | SideSign calls only after successful proof.                                           |
| CryptoUtilities.SRP                                      | Typealias to SRPClient.                                     | Alias only.                                                              | No use found in inspected Swift source.                                               |
| sha256(_:)                                               | SHA-256 digest.                                             | Optional 32-byte Data; no nil branch in implementation.                  | SideSign password preprocessing; tests.                                               |
| hmacSHA256(key:strings:)                                 | HMAC over concatenated UTF-8 strings.                       | Optional 32-byte Data; no separator framing.                             | SideSign SPD key/IV and app-token checksum; tests.                                    |
| pbkdf2SHA256(password,salt,rounds,outputLength)          | Manual PBKDF2-HMAC-SHA256.                                  | Nil only for nonpositive rounds/output size; no upper bounds.            | SideSign GSA KDF, CLI session/device storage, tests.                                  |
| aesCBCDecrypt(key,iv,ciphertext)                         | AES-CBC decrypt and PKCS#7 unpadding.                       | Nil for invalid lengths or caught crypto errors.                         | SideSign SPD decrypt; tests.                                                          |
| aesGCMDecrypt(key,nonce,aad,ciphertext,tag)              | AES-GCM open, authenticating AAD if nonempty.               | Nil for invalid key/nonce/tag or caught errors.                          | SideSign app-token response; tests.                                                   |

Sources: [SRPClient.swift](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L12-L150), [CryptoUtilities.swift](../../ref/sources/GSACryptoKit/Sources/CryptoUtilities.swift#L13-L108), [SideSign Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L48-L167), [SessionManager.swift](../../ref/SideStore/Dependencies/SideSign/CLI/SessionManager.swift#L122-L177), [DeviceDataManager.swift](../../ref/SideStore/Dependencies/SideSign/CLI/DeviceDataManager.swift#L59-L91)

SRPClient is a mutable reference type with no actor, lock or Sendable declaration. Utility methods are synchronous and
expose no shared mutable state. [SRPClient.swift](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L12-L36)

## 7. Internal execution flow

SRPClient.init parses N and initializes g=2 and k; it does not create a/A. startAuthentication generates and stores a/A.
processChallenge requires those properties, derives the secret and proofs, and stores K/expected M2. BigUInt is internal
and implements little-endian limbs, arithmetic, division, modular exponentiation and big-endian
serialization. [SRPClient.swift](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L14-L70), [SRPClient.swift](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L72-L149), [BigUInt.swift](../../ref/sources/GSACryptoKit/Sources/BigUInt.swift#L12-L75), [BigUInt.swift](../../ref/sources/GSACryptoKit/Sources/BigUInt.swift#L229-L380)

## 8. Cryptographic primitives

| Operation          | Parameters                                                                                      | Result and caveat                                                     |
|--------------------|-------------------------------------------------------------------------------------------------|-----------------------------------------------------------------------|
| SHA-256            | Crypto.SHA256; 32 bytes.                                                                        | SRP and password processing.                                          |
| HMAC-SHA256        | Full 32-byte MAC over UTF-8 strings concatenated without separators.                            | Fixed labels/fields in current SideSign use; no typed binary framing. |
| PBKDF2-HMAC-SHA256 | 32-byte HMAC output; four-byte big-endian block counter; result truncated to requested length.  | No rounds/output cap.                                                 |
| AES-CBC            | 128/192/256-bit key, 16-byte IV/block, PKCS#7 unpadding. IV accepts ≥16 bytes and uses first16. | No MAC/tag.                                                           |
| AES-GCM            | 128/192/256-bit key, 16-byte tag, nonce validated by Crypto API, optional AAD.                  | Open authenticates; SideSign supplies 16-byte nonce.                  |

Sources: [CryptoUtilities.swift](../../ref/sources/GSACryptoKit/Sources/CryptoUtilities.swift#L17-L108), [SideSign Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L389-L411)

Standard algorithm selection alone does not prove correct arithmetic, bounds, framing, API ordering, side-channel
behavior or current Apple compatibility. No timing, malformed-input, cross-platform-build or Apple acceptance checks
were performed.

## 9. SRP implementation

The implementation uses a 256-byte RFC 5054 2048-bit N and g=2. It computes k=SHA256 (N || pad (g)), with pad (g) equal
to 255 zero bytes followed by 0x02. It is an Apple-oriented SHA-256 SRP-6a-style variant; do not call it fully RFC5054
wire-compatible without more evidence. RFC 5054’s published calculations use SHA-1 and are comparison material, not
proof of Apple’s exact
protocol. [SRPClient.swift](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L14-L28), [SRPClient.swift](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L43-L54), [RFC 5054](https://www.rfc-editor.org/rfc/rfc5054.html)

| Step            | Actual formula/encoding                                                                     | Validation                                                         |
|-----------------|---------------------------------------------------------------------------------------------|--------------------------------------------------------------------|
| Client a/A      | a is random unsigned 256-bit input; A=g^a mod N; 256-byte big-endian A.                     | Does not reject a=0.                                               |
| Server B        | Unsigned big-endian parse.                                                                  | Rejects B mod N=0 only. No length, maximum, canonical-width check. |
| u               | SHA256(A_256 concatenated with raw received B bytes).                                       | Rejects u=0.                                                       |
| x               | h1=SHA256(":" UTF-8 concatenated with passwordBytes); x=SHA256(salt concatenated with h1).  | Username excluded from x; no salt policy.                          |
| v/base/exponent | v=g^x mod N; base=(B-kv) mod N; exp=a+u*x.                                                  | No explicit base=0 rejection.                                      |
| S/K             | S=base^exp mod N; K=SHA256(S_256).                                                          | K stored before M2 verification.                                   |
| M1              | SHA256((H(N) xor H(pad(g))) concatenated with H(username UTF-8), salt, A_256, raw B and K). | No length prefixes.                                                |
| M2              | SHA256(A_256 concatenated with M1 and K).                                                   | Stored for later verification.                                     |

Sources: [SRPClient.swift](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L60-L139), [BigUInt.swift](../../ref/sources/GSACryptoKit/Sources/BigUInt.swift#L37-L66), [BigUInt.swift](../../ref/sources/GSACryptoKit/Sources/BigUInt.swift#L383-L412)

RFC 5054 requires rejecting B mod N=0; this source does. It also accepts longer-than-256-byte or B>N values when the
remainder is nonzero. That is an absent encoding/range cap, not proof of an authentication bypass. Alternate encodings
alter u/M1 because raw B bytes enter the transcript. Tests use 256-byte B; no live Apple response or malformed-input
test establishes accepted
encodings. [RFC 5054 §2.5.3–2.6](https://www.rfc-editor.org/rfc/rfc5054.html), [SRPClient.swift](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L80-L92), [SRPClientTests.swift](../../ref/sources/GSACryptoKit/Tests/SRPClientTests.swift#L55-L174)

## 10. Randomness and ephemeral secrets

BigUInt.random fills 32 bytes using a local SystemRandomNumberGenerator and UInt8.random, masks excess bits and parses
unsigned big-endian. Apple documents the generator as automatically seeded and cryptographically secure whenever
possible; Apple platforms use
arc4random_buf. [BigUInt.swift](../../ref/sources/GSACryptoKit/Sources/BigUInt.swift#L414-L426), [Apple SystemRandomNumberGenerator documentation](https://developer.apple.com/documentation/swift/systemrandomnumbergenerator)

Zero is possible because there is no rejection loop; if a=0, A=1. This is an extremely low-probability edge for the
documented system generator, not a demonstrated exploit. Each startAuthentication call gets new randomness; no
deterministic production RNG or injectable test RNG was found. **Proposed:** reject zero if the protocol requires
nonzero a, then test bounds/uniqueness with an injectable test source.

## 11. Password processing and key derivation

SideSign trims surrounding whitespace/newlines and lowercases Apple ID. Password becomes UTF-8 then SHA-256. If server
sp equals s2k_fo, SideSign feeds the lowercase hexadecimal digest encoded as UTF-8; otherwise it feeds the raw 32-byte
digest. PBKDF2 uses server salt and server iteration count, requesting 32 bytes. GSACryptoKit then computes x from
colon + those PBKDF2 bytes and
salt. [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L18-L28), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L69-L112), [SRPClient.swift](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L94-L100)

PBKDF2 rejects nonpositive rounds/length, but has no upper bound. SideSign passes server i directly, so an abnormally
large positive value can cause excessive synchronous work. No salt length policy was found. This is availability
hardening, not a demonstrated exploit against Apple’s HTTPS
service. [CryptoUtilities.swift](../../ref/sources/GSACryptoKit/Sources/CryptoUtilities.swift#L34-L68), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L69-L105)

The same PBKDF2 utility is used by SideSign CLI session and device-data password storage at 100,000 rounds/32 bytes;
these are distinct local-storage
uses. [Constants.swift](../../ref/SideStore/Dependencies/SideSign/Sources/Constants.swift#L98-L113), [SessionManager.swift](../../ref/SideStore/Dependencies/SideSign/CLI/SessionManager.swift#L122-L177), [DeviceDataManager.swift](../../ref/SideStore/Dependencies/SideSign/CLI/DeviceDataManager.swift#L59-L91)

**Test-source attribution discrepancy:** CryptoUtilitiesTests calls its PBKDF2-HMAC-SHA256 fixtures RFC 6070 vectors.
RFC 6070 publishes HMAC-SHA1 vectors, so that attribution is inaccurate. The source does not identify a source for its
SHA-256 values; this audit records them as literal fixtures, not RFC 6070
evidence. [CryptoUtilitiesTests.swift](../../ref/sources/GSACryptoKit/Tests/CryptoUtilitiesTests.swift#L55-L100), [RFC 6070](https://www.rfc-editor.org/rfc/rfc6070.html)

## 12. SRP proof generation and verification

processChallenge computes M1 and stores K/expected M2. verifyServerProof returns false without expected state and
otherwise compares Data with ordinary equality; no constant-time primitive/guarantee is visible. sessionKey returns K
without a verified flag. No timing measurement was
taken. [SRPClient.swift](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L118-L149)

SideSign requires spd and M2, verifies M2 and throws on mismatch before reading K. Missing M2 also throws. No fallback
accepting a failed/missing M2 was found in this path. The ordering is a SideSign guarantee, not a GSACryptoKit
guarantee. [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L133-L167)

## 13. Encryption and decryption

SideSign derives SPD key/IV with HMAC (K, “extra data key:” / “extra data iv:”) and decrypts AES-CBC. The 32-byte HMAC
output gives an AES-256 key; CBC consumes the first 16 IV bytes. CBC has no tag, and M2 covers A, M1 and K, not SPD
ciphertext. HTTPS transport is therefore part of the visible integrity boundary. This is not a demonstrated
exploit. [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L151-L167), [SRPClient.swift](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L135-L145), [CryptoUtilities.swift](../../ref/sources/GSACryptoKit/Sources/CryptoUtilities.swift#L70-L83), [Constants.swift](../../ref/SideStore/Dependencies/SideSign/Sources/Constants.swift#L42-L52)

SideSign parses encrypted token et as 3-byte AAD, 16-byte nonce, ciphertext, 16-byte tag. AES-GCM open authenticates
ciphertext and AAD; failure terminates authentication. GSACryptoKit exposes only decrypt helpers; CLI storage uses
Crypto.AES.GCM.seal
directly. [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L389-L417), [CryptoUtilities.swift](../../ref/sources/GSACryptoKit/Sources/CryptoUtilities.swift#L85-L106), [SessionManager.swift](../../ref/SideStore/Dependencies/SideSign/CLI/SessionManager.swift#L159-L177)

## 14. Serialization and byte-level correctness

| Data            | Source behavior                                                                    | Caveat                                                                                        |
|-----------------|------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------|
| BigUInt bytes   | Parses unsigned big-endian into little-endian UInt64 limbs; serializes big-endian. | No negative representation.                                                                   |
| A/S             | Padded to 256 bytes.                                                               | Serializer truncates high bytes if requested width is too small; production A/S are modulo N. |
| B               | Parsed unsigned big-endian; raw bytes hashed in u and M1.                          | No canonical-width check; leading zeros preserve integer but alter transcript.                |
| g               | 255 zero bytes then 0x02.                                                          | Fixed group-width padding.                                                                    |
| Password        | UTF-8, SHA-256, optional lowercase hex UTF-8, PBKDF2.                              | Account is trim/lowercase; password has no Unicode normalization.                             |
| PBKDF2 counter  | Four-byte big-endian integer.                                                      | Output length unbounded.                                                                      |
| HMAC strings    | UTF-8 concatenation without separators.                                            | No typed framing.                                                                             |
| Encrypted token | 3-byte AAD + 16-byte nonce + ciphertext + 16-byte tag.                             | SideSign enforces overall length >35; no live payload inspected.                              |

Sources: [BigUInt.swift](../../ref/sources/GSACryptoKit/Sources/BigUInt.swift#L37-L66), [BigUInt.swift](../../ref/sources/GSACryptoKit/Sources/BigUInt.swift#L383-L412), [CryptoUtilities.swift](../../ref/sources/GSACryptoKit/Sources/CryptoUtilities.swift#L17-L25), [CryptoUtilities.swift](../../ref/sources/GSACryptoKit/Sources/CryptoUtilities.swift#L48-L67), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L398-L408)

## 15. SideSign integration

DeveloperPortal.authenticate accepts account, password, existing AnisetteData, Xcode version and callbacks. SideSign
normalizes account, constructs client metadata, creates SRPClient, sends init, parses challenge, preprocesses password
and calls processChallenge. It sends M1, requires spd/M2, verifies M2, decrypts/parses SPD, requires DSID/IDMS token,
handles 2FA/repair, requires sk/c, requests an app token, decrypts it with GCM, creates Session and fetches account
data. [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L18-L115), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L118-L191), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L193-L302), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L389-L462)

Requests use plist bodies and responses parse as plist or JSON, but required fields are concrete Data/String/Int casts.
The inspected URLSession.data path has no explicit body-size
cap. [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L305-L379), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L927-L930)

## 16. Apple authentication sequence

This is the source-visible call path, not a live Apple trace.

~~~mermaid
sequenceDiagram
    actor User
    participant App as SideStore sign-in flow
    participant Ani as Anisette provider boundary
    participant SS as SideSign DeveloperPortal
    participant GSA as GSACryptoKit
    participant Apple as Apple GSA and Developer Portal
    User ->> App: Provide account credentials
    App ->> Ani: Fetch Anisette data
    Ani -->> App: AnisetteData
    App ->> SS: authenticate(account, password, metadata, callbacks)
    SS ->> GSA: Create client; startAuthentication
    GSA-->>SS: A
SS->>Apple: GSA init (A2k, u, cpd, s2k/s2k_fo)
Apple-->>SS: c, s, i, B, sp
SS->>GSA: Password preprocessing ; processChallenge
GSA-->>SS: M1 ; K and expected M2 retained
SS->>Apple: GSA complete (M1)
Apple-->>SS: spd, M2, status
SS->>GSA: verifyServerProof(M2)
alt M2 valid
SS->>GSA: sessionKey
GSA-->>SS: K
SS->>SS: HMAC-derived AES-CBC decrypt and parse SPD
opt 2FA requested
SS->>Apple: Trusted-device or phone verification
Apple-->>SS: Verification result
SS->>App: Invoke callback
App-->>SS: User choice/code
SS->>GSA: New client on recursive authenticate call
end
SS->>Apple: Request app token ; AES-GCM decrypt
Apple-->>SS: Encrypted token response
SS->>Apple: Fetch account with created session
Apple-->>SS: Account response
SS-->>App: AuthSession
else M2 invalid
SS-->>App: Authentication error
end
~~~

Sources: [SideStore SignInOperation.swift](../../ref/SideStore/SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift#L65-L67), [SideStore SignInOperation.swift](../../ref/SideStore/SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift#L145-L171), [SideSign Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L48-L167), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L193-L232)

## 17. Two-factor authentication boundary

GSACryptoKit has no 2FA API. SideSign detects status au, top-level au, or hsc=409, creates a context with DSID, IDMS
token, same AnisetteData and Xcode version, then invokes a callback for trusted-device/SMS/voice selection and code.
Phone verification requires the PE token response header; incorrect codes retry, while rate limits and other typed
failures
throw. [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L193-L232), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L557-L562), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L582-L665), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L815-L894)

After success SideSign recursively calls authenticate with same password, AnisetteData and Xcode version. That entry
creates a new SRPClient. No new Anisette fetch is visible in the recursion. A task-local pushed-code flag prevents
repeating that pushed-code branch
indefinitely. [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L207-L232)

## 18. Session lifecycle

SRP K is temporary state used for SPD key/IV derivation and app-token checksum/decryption; it is not a Session field.
SideSign Session contains DSID, app auth token, AnisetteData, Xcode version, optional machine password, dates and TTL.
isValid checks optional expiry only and returns true when expiry is
absent. [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L151-L167), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L264-L302), [Session.swift](../../ref/SideStore/Dependencies/SideSign/Sources/Models/Session.swift#L11-L48)

A session object/token does not prove current Apple acceptance, Developer Portal access, signing identity, install
success or refresh
success. [Session.swift](../../ref/SideStore/Dependencies/SideSign/Sources/Models/Session.swift#L11-L28), [SIDESTORE.md §8](SIDESTORE.md#8-apple-authentication), [SIDESIGN.md §22](SIDESIGN.md#22-exactly-how-official-sidestore-uses-sidesign)

## 19. Sensitive data and memory ownership

| Material                      | Source-visible handling                                                                   |
|-------------------------------|-------------------------------------------------------------------------------------------|
| Plaintext password            | SideSign String -> UTF-8 Data -> SHA-256 -> raw/hex digest -> PBKDF2; no explicit wipe.   |
| Derived password/SRP material | Local Data/BigUInt values; no cleanup or zeroization API.                                 |
| Ephemeral a                   | Stored in SRPClient BigUInt limbs until overwritten or release.                           |
| K and expected M2             | Stored in SRPClient properties; no clear or consume state.                                |
| SPD plaintext                 | Data is parsed; DSID and IDMS token become Strings.                                       |
| App token/session             | App token enters SideSign Session. CLI serializes AuthSession before AES-GCM persistence. |
| Anisette                      | Kept in 2FA context and Session; provider/persistence are separate responsibilities.      |

Sources: [SRPClient.swift](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L30-L36), [SRPClient.swift](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L112-L149), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L91-L112), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L169-L191), [Session.swift](../../ref/SideStore/Dependencies/SideSign/Sources/Models/Session.swift#L11-L19)

No explicit wiping was found. Source inspection cannot establish whether Swift, CryptoKit, swift-crypto or allocator
internals clear a particular buffer; do not claim Data/String destruction securely erases secrets.

With verbose logging enabled SideSign logs A, salt, B, M1, M2, and plaintext DSID/IDMS token. A different app-token log
uses sanitizeTokens, but that does not protect the earlier direct IDMS-token interpolation. Logging is gated by
SideSignLogging.isLoggingEnabled; runtime activation and retention were not
observed. [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L55-L86), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L118-L149), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L175-L191), [Logging.swift](../../ref/SideStore/Dependencies/SideSign/Sources/Logging.swift#L48-L57), [Logging.swift](../../ref/SideStore/Dependencies/SideSign/Sources/Logging.swift#L94-L108)

SideSign CLI auto storage derives a key from username/hostname (and Linux machine ID, if available) via HKDF; password
mode uses PBKDF2 at 100,000 rounds. Files use AES-GCM and attempt 0600 permissions. This is not iOS Keychain/Secure
Enclave
protection. [SessionManager.swift](../../ref/SideStore/Dependencies/SideSign/CLI/SessionManager.swift#L122-L177), [SessionManager.swift](../../ref/SideStore/Dependencies/SideSign/CLI/SessionManager.swift#L264-L286), [Constants.swift](../../ref/SideStore/Dependencies/SideSign/Sources/Constants.swift#L98-L113)

## 20. Error taxonomy and propagation

| Failure                              | GSACryptoKit behavior                                  | SideSign behavior                                                                                        |
|--------------------------------------|--------------------------------------------------------|----------------------------------------------------------------------------------------------------------|
| SRP before start                     | processChallenge returns nil.                          | Maps to handshake error.                                                                                 |
| B divisible by N / u=0               | Returns nil.                                           | Fails handshake.                                                                                         |
| Missing c/s/i/B, spd or M2           | Outside GSACryptoKit.                                  | Throws bad-response/missing-key error.                                                                   |
| PBKDF2 nonpositive rounds/length     | Returns nil.                                           | Throws handshake error. No positive upper limit.                                                         |
| Bad M2                               | verifyServerProof returns false.                       | Throws before reading K.                                                                                 |
| CBC bad key/IV/data/padding          | Returns nil.                                           | Throws decrypt/format error.                                                                             |
| GCM bad key/nonce/tag/authentication | Returns nil.                                           | Throws handshake/malformed-token error.                                                                  |
| Network/server error                 | Outside GSACryptoKit.                                  | URLSession errors rethrow; server codes map to typed errors.                                             |
| 2FA bad code/rate limit/cancel       | Outside GSACryptoKit.                                  | Retry, throw rate-limit or userCancelled as appropriate.                                                 |
| BigUInt invariant error              | Internal underflow/division/modulus fatalError guards. | Fixed nonzero production modulus and guarded modular subtraction; latent arithmetic defect could trap.   |
| Cancellation                         | No async/cancellation API.                             | No explicit cancellation check in the inspected authentication method; framework behavior not exercised. |

Sources: [SRPClient.swift](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L72-L149), [BigUInt.swift](../../ref/sources/GSACryptoKit/Sources/BigUInt.swift#L145-L160), [BigUInt.swift](../../ref/sources/GSACryptoKit/Sources/BigUInt.swift#L229-L245), [CryptoUtilities.swift](../../ref/sources/GSACryptoKit/Sources/CryptoUtilities.swift#L41-L106), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L69-L167), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L333-L379), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L582-L665)

## 21. Input validation

| Input        | Checks found                                                                        | Gap / interpretation                                  |
|--------------|-------------------------------------------------------------------------------------|-------------------------------------------------------|
| SRP state    | Requires prior startAuthentication.                                                 | No typed state machine.                               |
| B            | Rejects B mod N=0.                                                                  | No max byte length, upper bound or canonical width.   |
| Salt         | Passed directly to KDF/SRP.                                                         | No length/nonempty policy.                            |
| PBKDF2 count | Int parsed; nonpositive rejected by utility.                                        | Positive server value unbounded.                      |
| M2           | Required as Data and compared.                                                      | No explicit constant-time primitive.                  |
| CBC          | Key 16/24/32, IV ≥16, nonempty block-aligned ciphertext, padding check.             | No authentication tag/size cap.                       |
| GCM token    | SideSign checks et count >35; helper validates key, nonce constructor, 16-byte tag. | HTTP body has no explicit size cap in inspected path. |
| N hex        | Parser validates even count/hex; static N is force-unwrapped.                       | Source constant defect could trap.                    |

Sources: [SRPClient.swift](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L26-L28), [SRPClient.swift](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L80-L92), [CryptoUtilities.swift](../../ref/sources/GSACryptoKit/Sources/CryptoUtilities.swift#L41-L105), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L389-L411), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L333-L353)

## 22. Concurrency and state management

SRPClient stores mutable a/A/K/expected M2, has no lock/actor/Sendable declaration and no reset/clear method. Concurrent
use of one shared instance could interleave fields; this is a source-level race possibility, not a reproduced race.
startAuthentication overwrites a/A but does not clear prior K/M2. SideSign creates a local client per authenticate
entry, including recursive 2FA authentication, so no shared instance was found
there. [SRPClient.swift](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L30-L36), [SRPClient.swift](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L60-L70), [SRPClient.swift](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L118-L149), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L48-L53), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L222-L232)

**Proposed:** treat each SRPClient as single-attempt, never share it across tasks, discard it on every failure, and do
not expose a key before verified M2.

## 23. Cryptographic dependency provenance

| Dependency                   | Relationship                                                                   | Platform / verification                                                                                                                                   | License/provenance evidence                                                                                       |
|------------------------------|--------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------|-------------------------------------------------------------------------------------------------------------------|
| swift-crypto 4.3.1           | Direct; exact revision bb4ba815dab96d4edc1e0b86d7b9acf9ff973a84.               | CryptoKit APIs re-exported on Apple under inspected conditional; BoringSSL sources used for selected non-Darwin platforms. No build/runtime verification. | Local license Apache-2.0; Package.swift records BoringSSL source commit 0226f30467f540a3f62ef48d453f93927da199b6. |
| swift-asn1 1.6.0             | Transitive through CryptoExtras; pin 9f542610331815e29cc3821d3b6f488db8715517. | Graph dependency; no GSACryptoKit ASN.1 call in inspected auth source.                                                                                    | Local license Apache-2.0.                                                                                         |
| OpenSSL XCFramework 3.6.2000 | Darwin-only test target, not GSACryptoKit runtime.                             | URL/checksum declared; artifact not downloaded or inspected.                                                                                              | Binary identity/license contents unverified.                                                                      |
| CryptoKit/CoreCrypto         | Apple implementation path via swift-crypto conditional re-export.              | Inferred from pinned source conditionals; no Apple build performed.                                                                                       | System implementation not binary verified here.                                                                   |
| BoringSSL                    | Vendored in swift-crypto.                                                      | Used on selected non-Darwin targets; no package build performed.                                                                                          | Preserve package notices; no legal compatibility conclusion.                                                      |

Sources: [GSACryptoKit Package.swift](../../ref/sources/GSACryptoKit/Package.swift#L5-L57), [Package.resolved](../../ref/sources/GSACryptoKit/Package.resolved#L1-L23), [swift-crypto Package.swift](../../ref/sources/swift-crypto/Package.swift#L16-L23), [swift-crypto Package.swift](../../ref/sources/swift-crypto/Package.swift#L41-L73), [swift-crypto Package.swift](../../ref/sources/swift-crypto/Package.swift#L165-L195), [AES_CBC.swift](../../ref/sources/swift-crypto/Sources/CryptoExtras/AES/AES_CBC.swift#L22-L27), [AES-GCM.swift](../../ref/sources/swift-crypto/Sources/Crypto/AEADs/AES/GCM/AES-GCM.swift#L14-L23), [swift-crypto LICENSE](../../ref/sources/swift-crypto/LICENSE.txt), [swift-asn1 LICENSE](../../ref/sources/swift-asn1/LICENSE.txt)

**Portability concern:** manifest adds OpenSSL to tests only on Darwin, while both test files import OpenSSL
unconditionally. A non-Darwin test build may fail to resolve it; no build was run to
confirm. [Package.swift](../../ref/sources/GSACryptoKit/Package.swift#L5-L19), [CryptoUtilitiesTests.swift](../../ref/sources/GSACryptoKit/Tests/CryptoUtilitiesTests.swift#L9-L14), [SRPClientTests.swift](../../ref/sources/GSACryptoKit/Tests/SRPClientTests.swift#L9-L13)

## 24. Complete consumer crosswalk

| Consumer                                | Use                                                                | Meaning                                                                 |
|-----------------------------------------|--------------------------------------------------------------------|-------------------------------------------------------------------------|
| SideSign DeveloperPortal Authentication | SRPClient, SHA256, PBKDF2, HMAC, AES-CBC decrypt, AES-GCM decrypt. | Primary GSA authentication consumer.                                    |
| SideSign CLI SessionManager             | PBKDF2.                                                            | Password-mode local AuthSession persistence; AES-GCM comes from Crypto. |
| SideSign CLI DeviceDataManager          | PBKDF2.                                                            | Password-protected local device data; AES-GCM comes from Crypto.        |
| CLI CommandHandler                      | Imports GSACryptoKit; targeted symbol search found no API use.     | Import-only/possibly unused.                                            |
| SideSignTests                           | Imports GSACryptoKit; no API calls found in inspected file.        | No use established there.                                               |
| SideStore app                           | No direct GSACryptoKit import/call found in targeted Swift search. | Calls SideSign.                                                         |
| AltSideStore app                        | No direct GSACryptoKit import/call found in targeted Swift search. | Calls same SideSign pin; app-level Anisette policy differs.             |

Sources: [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L8-L11), [SessionManager.swift](../../ref/SideStore/Dependencies/SideSign/CLI/SessionManager.swift#L122-L177), [DeviceDataManager.swift](../../ref/SideStore/Dependencies/SideSign/CLI/DeviceDataManager.swift#L59-L91), [CommandHandler.swift](../../ref/SideStore/Dependencies/SideSign/CLI/CommandHandler.swift#L8-L14), [SideSignTests.swift](../../ref/SideStore/Dependencies/SideSign/Tests/SideSignTests/SideSignTests.swift#L9-L15)

## 25. SideStore versus AltSideStore

Both repositories pin SideSign to 752d1ef602aa792a432ffa1e71646dc1ecf7363c. The SideSign Authentication.swift,
Package.swift, app AuthManager.swift and DeveloperPortalProxy.swift compared byte-for-byte equal. No SRP formula, proof
ordering, password preprocessing, 2FA API or session-construction difference was found in these inspected
files. [SideStore Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L18-L53), [AltSideStore Authentication.swift](../../ref/AltSideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L18-L53), [SideStore AuthManager.swift](../../ref/SideStore/SideStore/Core/Auth/AuthManager.swift#L140-L189), [AltSideStore AuthManager.swift](../../ref/AltSideStore/SideStore/Core/Auth/AuthManager.swift#L140-L189)

AltSideStore’s SignInOperation explicitly applies SideSign config before fetching Anisette; its config manager sanitizes
GrandSlam/AppleAuth user agents and defaults to a Windows/akd profile. Its Anisette provider disables on-device mode,
resolves server-advertised client-info/user-agent, aligns returned metadata and SideSign settings, and adds error-string
matching that can clear the ADI blob before retry handling. SideStore’s inspected provider can select on-device or
remote Anisette and has no equivalent profile-resolution path in that file. These are app-level metadata/retry
differences, not SRP
changes. [SideStore SignInOperation.swift](../../ref/SideStore/SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift#L145-L164), [AltSideStore SignInOperation.swift](../../ref/AltSideStore/SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift#L122-L176), [AltSideStore SideSignConfigManager.swift](../../ref/AltSideStore/SideStore/Core/Auth/SideSignConfigManager.swift#L15-L71), [SideStore AnisetteProvider.swift](../../ref/SideStore/SideStore/Core/Anisette/AnisetteProvider.swift#L12-L70), [AltSideStore AnisetteProvider.swift](../../ref/AltSideStore/SideStore/Core/Anisette/AnisetteProvider.swift#L159-L210), [AltSideStore AnisetteProvider.swift](../../ref/AltSideStore/SideStore/Core/Anisette/AnisetteProvider.swift#L306-L384)

## 26. Security findings and trust boundaries

No P0 issue was established. Priorities below are review priorities, not proof of a remote exploit.

| ID / priority | Finding                                                                                            | Preconditions/consequence                                                                           | Evidence status and validation                                     | Mitigation                                                                                    |
|---------------|----------------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------|--------------------------------------------------------------------|-----------------------------------------------------------------------------------------------|
| GSA-01 / P1   | Secret-dependent SRP exponentiation branches on exponent bits; custom arithmetic is variable-size. | Timing observer may distinguish work involving a+u*x.                                               | Variable-time source confirmed; exploitability not measured.       | Prefer reviewed constant-time SRP/big integers if compatible; specialist review/timing tests. |
| GSA-02 / P1   | Public API returns K without proof-verification state.                                             | Consumer that skips verifyServerProof may use an unconfirmed key.                                   | API fact confirmed; SideSign order protects its current path.      | Wrap exchange so K is unavailable before M2 success.                                          |
| GSA-03 / P1   | Server iteration count reaches unbounded synchronous PBKDF2.                                       | Excessive positive i can consume CPU.                                                               | Source confirmed; endpoint reachability/practical impact untested. | Validate protocol-appropriate upper bound and avoid UI-critical executor work.                |
| GSA-04 / P1   | Verbose auth logging interpolates plaintext IDMS token.                                            | Verbose enabled and logs accessible/retained; token exposure may permit session misuse.             | Log call confirmed; runtime activation unknown.                    | Redact/omit token and DSID; review raw response error logs.                                   |
| GSA-05 / P2   | SPD AES-CBC has no app-layer MAC and M2 excludes SPD bytes.                                        | Integrity relies on HTTPS/service behavior; ciphertext malleability matters if that boundary fails. | Construction confirmed; exploit not demonstrated.                  | Preserve TLS validation; verify protocol integrity assumptions.                               |
| GSA-06 / P2   | B and HTTP response have no explicit maximum size.                                                 | Oversized data may consume memory/arithmetic time if received.                                      | Missing bounds confirmed; practical reachability untested.         | Cap response/field sizes and enforce compatible B encoding.                                   |
| GSA-07 / P2   | Reused/concurrent SRPClient can retain stale K/M2 and race.                                        | Another consumer shares/reuses one instance.                                                        | Mutable source confirmed; SideSign reuse/race not found.           | Fresh single-use client per attempt; discard on failure.                                      |
| GSA-08 / P2   | Random a may be zero, yielding A=1.                                                                | Negligible-probability edge with current system RNG.                                                | Source confirmed; no zero observed.                                | Reject zero and test boundary.                                                                |
| GSA-09 / P2   | No explicit secret clearing found.                                                                 | Memory/crash inspection needed to expose residual data.                                             | Omission confirmed; runtime buffer erasure unresolved.             | Minimize lifetime/copies; use documented secure clearing where available.                     |
| GSA-10 / P2   | PBKDF2 output length has no cap/checked practical bound.                                           | Caller supplies extreme outputLength; current SideSign GSA requests 32.                             | Public API fact confirmed; not exercised.                          | Bound lengths and use checked arithmetic.                                                     |

Sources: [BigUInt.swift](../../ref/sources/GSACryptoKit/Sources/BigUInt.swift#L163-L180), [BigUInt.swift](../../ref/sources/GSACryptoKit/Sources/BigUInt.swift#L229-L343), [BigUInt.swift](../../ref/sources/GSACryptoKit/Sources/BigUInt.swift#L363-L380), [SRPClient.swift](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L142-L149), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L69-L105), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L183-L191), [CryptoUtilities.swift](../../ref/sources/GSACryptoKit/Sources/CryptoUtilities.swift#L34-L68)

## 27. byStore adoption decision

| Option                                                      | Assessment                                                                                                                                                                              |
|-------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| A. Integrate GSACryptoKit directly                          | High complexity: byStore must still implement GSA transport, password preprocessing, proof ordering, 2FA, token processing, session and errors. Direct API has caller-owned proof gate. |
| B. Reuse through SideSign                                   | Lowest complexity; SideSign already owns request sequence and callbacks. Couples byStore to SideSign API, logging and lifecycle.                                                        |
| C. byStore-owned abstraction around selected implementation | Modest adapter work; creates stable state/error/session boundary and replacement seam without custom SRP.                                                                               |

**Recommendation:** Select C using SideSign as the initial implementation (B underneath). Do not integrate raw
GSACryptoKit directly or implement custom SRP unless there is a concrete incompatibility. Do not use SideSign CLI file
persistence as byStore app persistence.

## 28. Recommended minimal architecture

**Proposed:** an AccountAuthentication coordinator calls an AnisetteProvider and a SideSignAuthenticator adapter,
receives typed state/results, and asks a byStore SessionStore to persist app tokens under the app’s Keychain policy. UI
does not handle SRP bytes. Certificate retrieval, signing, installation and refresh remain separate services that
consume session state.

~~~mermaid
flowchart LR
    UI[byStore UI] --> Coordinator[AccountAuthentication coordinator]
    Coordinator --> Ani[AnisetteProvider]
    Ani --> AniImpl[AnisetteKit and selected provider]
    Coordinator --> Adapter[SideSignAuthenticator adapter]
    Adapter --> SideSign[SideSign DeveloperPortal]
    SideSign --> GSA[GSACryptoKit behind SideSign]
    SideSign --> Apple[Apple GSA and Developer Portal]
    Coordinator --> Store[SessionStore with Keychain policy]
    Store --> Coordinator
    Coordinator --> UI
    Store --> Cert[Certificate retrieval]
    Cert --> Sign[Signing]
    Sign --> Install[Install and refresh]
~~~

Proposed only; not implemented
functionality. [ANISSETTEKIT.md §14](ANISSETTEKIT.md#14-gsacryptokit-relationship), [SIDESIGN.md §25](SIDESIGN.md#25-bystore-architecture-recommendations), [SIDESTORE.md §8](SIDESTORE.md#8-apple-authentication)

## 29. Authentication state machine

~~~mermaid
stateDiagram-v2
    [*] --> SignedOut
    SignedOut --> AcquiringAnisette
    AcquiringAnisette --> AwaitingCredentials: metadata ready
    AcquiringAnisette --> Failed: provider error
    AwaitingCredentials --> StartingAttempt: credentials supplied
    StartingAttempt --> AwaitingChallenge: A submitted
    AwaitingChallenge --> Deriving: challenge validated
    AwaitingChallenge --> Failed: malformed/missing fields
    Deriving --> VerifyingServer: M1 submitted
    Deriving --> Failed: KDF/SRP error
    VerifyingServer --> Decrypting: M2 valid
    VerifyingServer --> Failed: M2 invalid
    Decrypting --> AwaitingTwoFactor: required
    Decrypting --> CreatingSession: no challenge
    Decrypting --> Failed: decrypt/parse/token error
    AwaitingTwoFactor --> StartingAttempt: accepted; fresh SRP
    AwaitingTwoFactor --> Failed: rejected/rate-limited/cancelled
    CreatingSession --> SessionReady
    SessionReady --> SessionExpired: expiry or service rejection
    SessionExpired --> AcquiringAnisette: reauth requested
    Failed --> AcquiringAnisette: deliberate retry
    Failed --> SignedOut: abandon
    SessionReady --> [*]
~~~

**Proposed:** Session presence does not mean the service currently accepts it; authentication success does not prove
Developer Portal access, certificates, signing, install or refresh.

## 30. Failure recovery

| Failure                              | Proposed byStore behavior                                                                      |
|--------------------------------------|------------------------------------------------------------------------------------------------|
| Anisette/provider failure            | Report provider state separately; do not claim account rejection.                              |
| Missing/malformed challenge          | Fail attempt closed; classify response error; retry only with a fresh SRP client.              |
| KDF/SRP validation failure           | Discard attempt and temporary state.                                                           |
| Incorrect credentials/M2             | Do not accept SPD/session data.                                                                |
| SPD decrypt/parse failure            | Reject complete attempt.                                                                       |
| 2FA incorrect code                   | Let callback retry; preserve rate-limit and cancellation as typed outcomes.                    |
| 2FA accepted                         | Follow SideSign behavior: recurse with fresh client and supplied metadata.                     |
| App-token GCM failure                | Reject session creation.                                                                       |
| Network/cancellation                 | Preserve error class; never reuse stale SRP state.                                             |
| Session expiration/service rejection | Reauthenticate through account boundary; do not imply certificate/sign/install work completed. |

Proposal only. Current SideSign errors are summarized in
§20. [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L133-L167), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L582-L665), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L839-L894)

## 31. Proposed test matrix

All statuses below describe inspected source only; none were run.

| Test objective                   | Setup / expected result                                                 | Offline / Apple required | Existing source status                                                       |
|----------------------------------|-------------------------------------------------------------------------|--------------------------|------------------------------------------------------------------------------|
| SHA-256 known answers            | abc, empty, inputs; exact digest.                                       | Offline / No             | Test source present; not run.                                                |
| HMAC-SHA256                      | Independent vector and concatenation cases; 32-byte result.             | Offline / No             | Crypto comparison and OpenSSL cross-check source; not run.                   |
| PBKDF2-SHA256                    | Official SHA-256 vectors, rounds 1/2/multiple blocks.                   | Offline / No             | Literals/OpenSSL source; RFC 6070 label inaccurate; not run.                 |
| AES-CBC                          | Valid padding and malformed key/IV/length/padding.                      | Offline / No             | Roundtrip/failure cases present; not run.                                    |
| AES-GCM                          | Valid AAD/tag, altered AAD/ciphertext/tag.                              | Offline / No             | Roundtrip and tag/cipher tamper present; AAD-tamper case not found; not run. |
| SRP happy/wrong password         | Synthetic server; matching M1/M2/K, wrong password mismatch.            | Offline / No             | Source cases present; not run.                                               |
| B=0/multiple N/range/length      | Zero, N, 2N, N+1, >256 bytes, short and leading zero.                   | Offline / No             | Only all-zero case present; others absent.                                   |
| Salt boundaries                  | Empty/minimal/normal/oversized.                                         | Offline / No             | Not found.                                                                   |
| Randomness                       | Force zero and compare independent sessions.                            | Offline / No             | No injectable RNG/edge case found.                                           |
| M2 behavior                      | Missing state, wrong size, mutated proof; no key before verified.       | Offline / No             | Tampered proof exists; key-gating/missing/size absent.                       |
| PBKDF2 extremes                  | Nonpositive, upper allowed rounds and huge length; bounded/no overflow. | Offline / No             | No bounds tests found.                                                       |
| Malformed token/nonce/tag        | Short wire value and invalid cryptographic fields fail closed.          | Offline / No             | Utility GCM tampering exists; wire parser tests absent.                      |
| Concurrency/reuse                | Separate clients, shared misuse, object reuse after failure.            | Offline / No             | Not found.                                                                   |
| Cancellation                     | Cancel PBKDF2/request/callback and discard state.                       | Mock offline / No        | No explicit GSACryptoKit cancellation API; not tested.                       |
| 2FA success/rejection/rate limit | Mock SideSign transport and callback state.                             | Mock offline / No        | No relevant auth/2FA test found in inspected SideSign test file.             |
| Session expiry/account switching | Missing/expired TTL and account changes.                                | Offline / No             | Not found in inspected SideSign tests.                                       |
| Authorized Apple end-to-end      | Test account and user authorization.                                    | No / Yes                 | Not performed; excluded from this audit.                                     |

Sources: [CryptoUtilitiesTests.swift](../../ref/sources/GSACryptoKit/Tests/CryptoUtilitiesTests.swift#L19-L221), [CryptoUtilitiesTests.swift](../../ref/sources/GSACryptoKit/Tests/CryptoUtilitiesTests.swift#L223-L301), [SRPClientTests.swift](../../ref/sources/GSACryptoKit/Tests/SRPClientTests.swift#L39-L323), [SRPClientTests.swift](../../ref/sources/GSACryptoKit/Tests/SRPClientTests.swift#L325-L402), [SideSignTests.swift](../../ref/SideStore/Dependencies/SideSign/Tests/SideSignTests/SideSignTests.swift#L14-L101)

## 32. Confirmed findings

1. GSACryptoKit implements SRP and crypto helpers; SideSign owns protocol orchestration, Anisette use, 2FA and session
   creation.
2. SRP uses fixed 2048-bit N, g=2, SHA-256, 256-byte A/S, and the formulas in §9.
3. SideSign performs password preprocessing; GSACryptoKit receives PBKDF output and derives x.
4. SideSign verifies M2 before K retrieval; library API does not enforce it.
5. SPD uses unauthenticated AES-CBC at the application layer; token uses AES-GCM tag/AAD verification.
6. CLI storage also uses PBKDF2, separately from GSA login.
7. Both apps pin the same SideSign auth code; observed differences concern Anisette/header/retry behavior.
8. Test source includes known-answer crypto cases, synthetic SRP, OpenSSL interop and a Darwin corecrypto path; none
   executed.

## 33. Inferences and unresolved questions

- **Inferred:** variable-time exponentiation may expose secret-dependent timing; exploitability/remote observability not
  demonstrated.
- **Inferred:** excessive positive iterations or oversized fields may consume resources if a response reaches the app;
  practical endpoint bounds unknown.
- **Unresolved:** current Apple acceptance of B encoding, salt size, iteration limits and 16-byte GCM nonce.
- **Unresolved:** secret clearing in Swift/CryptoKit/swift-crypto internals; CBC padding timing impact.
- **Unresolved:** cross-platform builds and OpenSSL test-target issue; no compilation.
- **Unresolved:** SPD integrity requirements beyond visible M2 and HTTPS, and live service behavior.
- **Not found:** direct app GSACryptoKit calls, alternate SRP implementation, SideSign proof bypass, or full mocked
  GSA/2FA tests.

## 34. Prioritized recommendations

1. **P1:** Keep K inaccessible until M2 succeeds; retain SideSign’s current ordering.
2. **P1:** Bound server iteration count, response size and B length before PBKDF2/BigUInt work.
3. **P1:** Redact IDMS token and DSID logging; review raw response error logs.
4. **P1:** Specialist review of variable-time BigUInt; prefer vetted constant-time implementation if compatible, not
   custom SRP.
5. **P2:** Treat SRPClient as single-use and test stale-state/concurrency behavior.
6. **P2:** Confirm canonical B and salt constraints with authorized protocol evidence.
7. **P2:** Confirm SPD integrity assumptions and preserve TLS validation.
8. **P2:** Build/test supported platforms and resolve Darwin-only OpenSSL import discrepancy.
9. **P2:** Add independent PBKDF2-SHA256 vectors and missing edge/2FA/cancel tests; correct RFC 6070 attribution in a
   future source change.
10. Keep AGPL/legal review separate from this technical audit; preserve license
    texts. [LICENSE](../../ref/sources/GSACryptoKit/LICENSE)

## 35. Source reference index

| Topic                             | Local evidence                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         |
|-----------------------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| Main APIs and arithmetic          | [SRPClient.swift](../../ref/sources/GSACryptoKit/Sources/SRPClient.swift#L12-L150), [CryptoUtilities.swift](../../ref/sources/GSACryptoKit/Sources/CryptoUtilities.swift#L13-L108), [BigUInt.swift](../../ref/sources/GSACryptoKit/Sources/BigUInt.swift#L12-L447)                                                                                                                                                                                                                                                                     |
| Package graph                     | [Package.swift](../../ref/sources/GSACryptoKit/Package.swift#L1-L57), [Package.resolved](../../ref/sources/GSACryptoKit/Package.resolved#L1-L23)                                                                                                                                                                                                                                                                                                                                                                                       |
| Tests                             | [SRPClientTests.swift](../../ref/sources/GSACryptoKit/Tests/SRPClientTests.swift#L39-L402), [CryptoUtilitiesTests.swift](../../ref/sources/GSACryptoKit/Tests/CryptoUtilitiesTests.swift#L19-L301)                                                                                                                                                                                                                                                                                                                                     |
| SideSign auth/session             | [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L18-L462), [Authentication.swift](../../ref/SideStore/Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift#L557-L930), [Session.swift](../../ref/SideStore/Dependencies/SideSign/Sources/Models/Session.swift#L11-L48)                                                                                                                                                                                     |
| CLI KDF consumers                 | [SessionManager.swift](../../ref/SideStore/Dependencies/SideSign/CLI/SessionManager.swift#L122-L286), [DeviceDataManager.swift](../../ref/SideStore/Dependencies/SideSign/CLI/DeviceDataManager.swift#L59-L181)                                                                                                                                                                                                                                                                                                                        |
| swift-crypto                      | [Package.swift](../../ref/sources/swift-crypto/Package.swift#L16-L23), [Package.swift](../../ref/sources/swift-crypto/Package.swift#L41-L73), [Package.swift](../../ref/sources/swift-crypto/Package.swift#L165-L195)                                                                                                                                                                                                                                                                                                                  |
| SideStore/AltSideStore comparison | [SideStore SignInOperation.swift](../../ref/SideStore/SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift#L122-L171), [AltSideStore SignInOperation.swift](../../ref/AltSideStore/SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift#L122-L176), [AltSideStore AnisetteProvider.swift](../../ref/AltSideStore/SideStore/Core/Anisette/AnisetteProvider.swift#L159-L210), [AltSideStore SideSignConfigManager.swift](../../ref/AltSideStore/SideStore/Core/Auth/SideSignConfigManager.swift#L15-L71) |
| Existing byStore context          | [REF.md](../REF.md), [SIDESTORE.md](SIDESTORE.md), [SIDESIGN.md](SIDESIGN.md), [ANISSETTEKIT.md](ANISSETTEKIT.md), [CODESIGNKIT.md](CODESIGNKIT.md)                                                                                                                                                                                                                                                                                                                                                                                    |

## 36. Final validation status

| Validation                                  | Status                                                                                                                                                                                     |
|---------------------------------------------|--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| Source revision/integrity                   | Expected pins matched; reference worktrees clean at inspection.                                                                                                                            |
| Source inspection                           | Completed for GSACryptoKit, relevant package graph/tests, SideSign auth/2FA/token/session/CLI KDF paths and specified app comparison paths.                                                |
| Test inspection                             | Completed; coverage and gaps documented.                                                                                                                                                   |
| Test execution                              | Not performed, as required.                                                                                                                                                                |
| Build/platform matrix                       | Not performed.                                                                                                                                                                             |
| Binary verification                         | Not performed; OpenSSL artifact not downloaded.                                                                                                                                            |
| Live Apple authentication/device validation | Not performed.                                                                                                                                                                             |
| byStore implementation                      | Proposed only; no app code changed.                                                                                                                                                        |
| Final repository/documentation checks       | Passed: intended documentation files only; /ref remains ignored; local links/line anchors, table widths and Mermaid fences checked; diff whitespace clean; no staged or committed changes. |

**Verdict:** AUDIT ACCEPTED WITH OPEN VALIDATION GATES. Critical static source paths were traced. Test/build execution,
cross-platform backend confirmation, runtime timing/memory behavior, protocol limits, and authorized Apple service
acceptance remain open.
