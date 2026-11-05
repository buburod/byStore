# CodeSignKit source audit

## 1. Audit metadata and evidence

- **Date:** 2026-11-05, Europe/Lisbon.
- **Scope:** complete static inspection of the pinned CodeSignKit library, CLI, manifests,
  README/license, all test sources and the relevant pinned consumer/dependency boundaries.
- **Purpose:** an implementation reference for byStore's independent signing subsystem.
  No signing, application builds, authentication, credential access, device actions,
  dependency resolution, package updates, commits or pushes were performed.
- **Status:** static source and integration audit complete. Cryptographic correctness,
  malformed-input behavior, Apple acceptance and physical-device compatibility remain
  subject to the validation plan in §19.

| Checkout                              | Verified revision                          | Role                                      |
|---------------------------------------|--------------------------------------------|-------------------------------------------|
| `ref/sources/CodeSignKit`             | `d0c67710fda9a2646b9e829cb2cf443892728371` | Primary implementation, detached HEAD     |
| `ref/SideStore/Dependencies/SideSign` | `752d1ef602aa792a432ffa1e71646dc1ecf7363c` | Signing and identity consumer             |
| `ref/SideStore`                       | `cd260851ae99bf1fc946b123db24e89c8cd21dc6` | Official application consumer, `develop`  |
| `ref/sources/swift-crypto`            | `bb4ba815dab96d4edc1e0b86d7b9acf9ff973a84` | Resolved 4.3.1 primitive/backend boundary |
| `ref/sources/swift-asn1`              | `9f542610331815e29cc3821d3b6f488db8715517` | Resolved 1.6.0 ASN.1 boundary             |

These pins were checked before source investigation and again at completion.
The root byStore branch is `dev`, HEAD
`2a0a5b7abd6be07e53ae70923a50a1b0ded2a264`.
Pre-existing modified REF/SIDESTORE documentation, untracked SIDESIGN documentation and
`.idea/` were preserved. This task adds CODESIGNKIT and makes targeted REF/SIDESIGN edits.

The [REF evidence vocabulary](../REF.md#1-metadata-and-scope) applies:
**Verified** is supported by inspected implementation; **Inferred** is a consequence
reasoned from it; **Unverified** needs execution or missing evidence; **Not found** means
a scoped search found no implementation. Security classifications in §14 are separate
from these evidence labels. No finding is labeled a verified vulnerability here.

Evidence range links lead to the first indexed item in that range.
Paths in tables use CS = CodeSignKit, SS = SideSign and ST = SideStore, rooted at the
checkouts above. Evidence IDs resolve to pinned source paths, symbols and line links in
[§21](#21-source-reference-index). Read [SIDESIGN.md](SIDESIGN.md) for portal/auth/archive
behavior and [SIDESTORE.md](SIDESTORE.md) for application/device orchestration; this
report extends those audits without duplicating their complete workflows.

## 2. Executive assessment

**Verified:** CodeSignKit implements file discovery, Mach-O rewriting, resource hashing,
CodeDirectory/requirements/SuperBlob assembly, RSA CMS construction, a limited verifier,
PKCS#12 import/export, X.509 metadata parsing and CSR generation. CryptoExtras supplies
RSA and AES-CBC; Crypto supplies hashes/HMAC. Much of the ASN.1, PBKDF2, PKCS#12 KDF,
RC2 and Triple-DES logic is implemented locally. The runtime has native crypto
boundaries despite the README's pure-Swift description. [C01–C20](#c01), [D01–D05](#d01)

The initial-install consumer path is:

`SideStore ResignAppOperation → SideSign AppBundleSigner → CodeSigner.sign →`
`CodeResourcesBuilder + MachOSigner → CodeDirectoryBuilder + CMSSigner →`
`atomic replacement of each executable in the supplied application directory`.

CodeSignKit does not unpack/repack IPAs, obtain or authenticate provisioning profiles,
register capabilities, select devices, install applications or implement refresh.
Normal SideStore refresh installs renewed profiles without entering this signing path.
[§15](#15-sidesign-integration-matrix), [§16](#16-sidestore-integration)

The main adoption gates are concrete implementation limits:

1. P12 export ignores its password and emits an unencrypted key bag without MacData.
   Import ignores MacData, selects the first certificate and does not establish that
   certificate and key correspond. PBKDF2 optional/default parameter handling is limited.
2. The verifier does not bind resource/plist/entitlement/requirements blobs back to
   CodeDirectory special slots, does not evaluate requirements or provisioning, and
   does not validate certificate trust. `strict` adds no verification policy.
3. Mach-O rewriting trusts offsets and header space; FAT64 verification/removal use
   FAT32 field layouts. Malformed sizes can reach traps, truncation or large allocations.
4. The active requirements compiler writes requirement type 1 and match operation 0
   while calling them designated/equality; Apple's enums define designated = 3 and
   equality = 1. DER entitlement Boolean TRUE is emitted as `01`, not canonical `FF`.
5. Traversal can resolve signing targets outside the root; resource reads can silently
   hash empty bytes. The operation is not transactional across the application tree.

These are source-backed limitations and validation priorities, not evidence of a
successful exploit or proof that every produced signature fails. **Inferred:** byStore
should place any reuse behind a narrow adapter, explicit identity/profile policy,
contained staging, format validation and independent output verification. An adapter
alone cannot repair malformed signatures or settle license obligations. [§§7–14,17–19]

## 3. Source architecture

The library target contains 20 Swift files (4,953 lines at this revision), with one CLI
file and eight test/fixture files (1,279 lines). There are no library-owned C targets or
runtime shell invocations. Package products are the automatic-type `CodeSignKit`
library and the `codesigntoolkit` executable. [C00](#c00), [C21](#c21), [T01–T08](#t01)

| Source file                      | Concrete responsibility                                                        | Relationships                                            |
|----------------------------------|--------------------------------------------------------------------------------|----------------------------------------------------------|
| `CodeSigner.swift`               | Filesystem coordinator; discovery, resource creation, per-file writes, removal | Calls parser, resource builder and Mach-O signer         |
| `MachOSigner.swift`              | Thin/FAT signing and stripping, header/linkedit changes                        | Uses CD, requirements, DER, CMS and SuperBlob builders   |
| `MachOParser.swift`              | Executable lookup, selected-slice metadata and blob extraction                 | Byte helpers; heuristic certificate scan                 |
| `CodeDirectoryBuilder.swift`     | Version 0x20400 header, page/special-slot hash table                           | Crypto SHA1/SHA256                                       |
| `CodeResourcesBuilder.swift`     | Parallel file hashes and weighted regex rules → XML plist                      | Constants; Crypto; Foundation/Dispatch                   |
| `CMSSigner.swift`                | Detached RSA-SHA256 CMS, signed/unsigned attributes, embedded chain            | P12 parser, ASN1Helper, CryptoExtras                     |
| `PKCS12Parser.swift`             | SafeBag extraction, PBE/PBES2 decryption, local KDFs                           | RSA/AES/HMAC, local legacy ciphers                       |
| `PKCS12Builder.swift`            | Unencrypted cert/key SafeBags and PFX wrapping                                 | ASN1Helper; password parameter unused                    |
| `CSRBuilder.swift`               | RSA2048 key generation and PKCS#10 request construction                        | CryptoExtras RSA + SHA256                                |
| `ASN1Helper.swift`               | Hand-written TLV/DER helpers and X509Certificate metadata                      | SwiftASN1 used for OID serialization                     |
| `DEREncoder.swift`               | Entitlement plist/value representation                                         | Foundation plist parsing; local TLV encoding             |
| `LegacyCiphers.swift`            | Internal RC2/Triple-DES CBC decryption and padding checks                      | Local tables/key scheduling/block operations             |
| `RequirementsCompiler.swift`     | Active identifier/Apple-anchor/OU expression and set wrapper                   | Local binary opcodes                                     |
| `RequirementsBuilder.swift`      | Legacy identifier-only requirements and empty set                              | Not the active MachOSigner builder                       |
| `SuperBlobBuilder.swift`         | Slot directory, XML/DER wrappers, legacy requirements helper                   | Contiguous Data assembly                                 |
| `SignatureVerifier.swift`        | Limited page/CMS/resource/deep checks                                          | Parser, local ASN.1, RSA                                 |
| `TimestampAuthorityClient.swift` | Optional RFC3161 request/network/response helper                               | Foundation URLSession; not called by signing coordinator |
| `Data+Binary.swift`              | Public endian integer reads/writes                                             | `loadUnaligned`, Data growth/replacement                 |
| `CodeSignerTypes.swift`          | Errors, option bits, Mach-O/signature constants                                | No policy enforcement merely from flag names             |
| `Constants.swift`                | Recognized filename extensions and resource rules                              | Does not establish format/OS compatibility               |

```mermaid
flowchart TD
    App["SideStore install or full resign"] --> SS["SideSign AppBundleSigner"]
    SS --> Coord["CodeSigner filesystem coordinator"]
    Coord --> Parse["MachOParser target lookup"]
    Coord --> Res["CodeResourcesBuilder"]
    Coord --> MS["MachOSigner thin or FAT slices"]
    MS --> Req["RequirementsCompiler"]
    MS --> Ent["DEREncoder and XML wrapper"]
    MS --> CD["CodeDirectoryBuilder"]
    MS --> CMS["CMSSigner"]
    MS --> SB["SuperBlobBuilder"]
    CMS --> P12["PKCS12Parser"]
    P12 --> Legacy["Local KDFs, RC2 and Triple-DES"]
    CMS --> ASN["ASN1Helper and X509Certificate"]
    P12 --> ASN
    ASN --> SA["SwiftASN1 OID serializer"]
    CD --> Crypto["Crypto hashes"]
    Res --> Crypto
    P12 --> Extra["CryptoExtras RSA and AES-CBC"]
    CMS --> Extra
    Verify["SignatureVerifier optional consumer API"] --> Parse
    Verify --> Extra
```

No arrow from signing to SignatureVerifier exists: signing success means generated
bytes were written, not that the verifier or an independent authority accepted them.

## 4. Public API inventory

This inventory groups related members; the evidence index links every defining file.
The mutable builders are not actors or documented thread-safe services. Most operations
are synchronous; only TSA fetching is async. [C01–C20](#c01)

| Type/API                                                                                                                                        | Input → output contract                                               | Errors / important limit                                                            |
|-------------------------------------------------------------------------------------------------------------------------------------------------|-----------------------------------------------------------------------|-------------------------------------------------------------------------------------|
| `CodeSigner.sign(appPath:keyData:password:teamID:options:entitlementProvider:progress:)`                                                        | Existing file/bundle + P12 + path-to-XML callback → mutations, `Void` | Throws; no return artifact, transaction or verification                             |
| `CodeSigner.signAdHoc`                                                                                                                          | Same tree without identity, default empty XML → mutations             | Union `.adHoc`; does not provision/install                                          |
| `CodeSigner.removeSignature(at:deep:)`                                                                                                          | Existing tree → deletes own `_CodeSignature`, rewrites executables    | Removal errors partly suppressed; deep default true                                 |
| `MachOSigner.init`, `sign()`                                                                                                                    | Data + IDs/XML/plist/resources/optional CMS/options → new Data        | Throws on some structural/crypto errors; not all invalid inputs become errors       |
| `MachOSigner.removeSignature(binaryData:)`                                                                                                      | Signed Data → stripped Data                                           | FAT64 layout and tail assumptions in §9                                             |
| `MachOParser.init(url:)`, `init(data:)`, `url`                                                                                                  | URL read/mapped or caller Data → parser                               | URL init throws read/lookup errors; Data init is nonthrowing and does not validate  |
| `isMachOBinary`, `findExecutable`                                                                                                               | URL → magic check / candidate URL                                     | Four-byte recognition and heuristic location only                                   |
| Static/instance `entitlements`, `requirements`                                                                                                  | URL or stored bytes → String                                          | XML payload extraction; binary requirements are UTF8-decoded, not decompiled        |
| `getThinBinaryData`                                                                                                                             | Thin/FAT input → selected slice                                       | ARM64 preferred, otherwise first usable slice; not all architectures                |
| `bundleIdentifier`, `teamID`, `cdHash`, `getCDHashes`                                                                                           | Primary CD → IDs / digest / hex list                                  | Full digest, selected slice; plural API is not all CDs/all slices                   |
| `certificates`, `x509Certificates`                                                                                                              | CMS wrapper → heuristic DER list / metadata models                    | No chain validation; scan limits in §8                                              |
| `extractCodeDirectoryBlob`, `extractSignatureBlob`, `extractEntitlementsBlob`, `extractDEREntitlementsBlob`, `extractRequirementsBlob`          | Stored signature → full selected child blob                           | Throws `MachOParserError`; child format validation incomplete                       |
| `architectures`, `minimumOSVersion`, `platformType`, `linkedLibraries`, `isEncrypted`, `entryPoint`, `segments`                                 | Header/load commands → diagnostic values                              | Partial metadata, incorrect platform map; segment tuples contain VM values          |
| `CodeDirectoryBuilder.init`, `setSpecialSlot`, `setSpecialSlotDigest`, `build`                                                                  | Binary/limits/flags/IDs + slot data/digests → CD Data                 | Nonthrowing; unchecked sizes, shifts, digest lengths and hash IDs                   |
| `CodeResourcesBuilder.init`, `build`                                                                                                            | Bundle/executable filename/rules → XML Data                           | Throws enumeration/serialization errors; file read errors become empty Data         |
| `CMSSigner.init`, `leafCertificate`, `getLeafCertificateSHA1`, `sign`                                                                           | P12/password, CD and optional token → metadata / CMS BlobWrapper      | Deferred parsing; RSA only; leaf metadata failures return nil                       |
| `PKCS12Parser.init`, `leafCertificate`, `intermediateCertificates`, `privateKeyDER`, `rsaPrivateKey`                                            | P12/password → extracted first cert/key and additional certs          | Throws if no RSA key/cert; no MacData or correspondence validation                  |
| `PKCS12Builder.build`                                                                                                                           | Cert DER + optional key DER + optional password → PFX Data            | Declared throws; unencrypted bags, no MAC, no meaningful password use               |
| `CSRSubject.init` and fields                                                                                                                    | Country/state/locality/organization/commonName → values               | Defaults US/CA/Los Angeles/CodeSignKit; no DN policy validation                     |
| `CSRBuilder.generate`                                                                                                                           | Subject → CSR PEM/DER and private key PEM/DER tuple                   | Generates fresh RSA2048; throws dependency errors                                   |
| `X509Certificate.init(der:metadata:)`                                                                                                           | Certificate-like DER → optional Codable/Sendable metadata model       | Parsing/fingerprint, not certificate validation                                     |
| `SignatureVerifier.verify(url:deep:strict:)`, `verify(binaryData:path:)`                                                                        | URL/tree or bytes → `VerificationResult`                              | Nonthrowing surface; malformed-input traps remain possible; strict inert            |
| `VerificationResult.init` and fields                                                                                                            | Boolean/path/IDs/hash/subject/errors/warnings → report                | `isValid` means implemented checks found no errors, not Apple trust                 |
| `DEREncoder.encodeLength`, `encodeTLV`, `encodeValue`, `encodePlistXML`                                                                         | Length/tag/value/XML → Data or nil                                    | Unsupported values return nil; TRUE encoding issue in §10                           |
| `RequirementsCompiler.compileDesignatedRequirement`, `wrapInRequirementsSet`                                                                    | IDs or single blob → requirement set                                  | Active implementation; constants mismatch in §10                                    |
| `RequirementsBuilder.buildDesignatedRequirement`, `buildEmpty`                                                                                  | ID/unused certSHA1 → identifier-only or empty set                     | Legacy route, distinct from compiler                                                |
| `SuperBlobBuilder.init`, `addBlob`, `addEntitlementsBlob`, `addDEREntitlementsBlob`, `addEmptyRequirementsBlob`, `addRequirementsBlob`, `build` | Ordered arbitrary blobs → embedded SuperBlob                          | Duplicate types/invalid children allowed; legacy requirement helper is not compiler |
| `TimestampAuthorityClient.init`, `createRequestData`, `fetchTimestampToken`, `extractTimeStampToken`                                            | Digest/server/timeout → request/token                                 | Optional network helper; envelope and trust limits in §8                            |

`X509Certificate` exposes `id` (= serial hex), raw/serial/issuer/subject/SPKI DER,
`serialNumberHex`, `subjectSummary`, `commonName`, `organizationalUnit`, nullable dates,
SHA1 fingerprint and mutable `[String:String] metadata`. Conformances include Codable,
Equatable, Hashable, Identifiable and Sendable. They provide storage/identity semantics,
not authenticity. Identical serials from different issuers can share its `id`.

`ASN1Helper` publicly exposes pre-encoded content/signature/PBE OIDs and `encodeOID`,
`encodeLength`, `encodeTLV`, `sequence`, `set`, `octetString`, both `integer` overloads,
`null`, `utcTime`, `generalizedTime`, `algorithmIdentifier`, `contextual`, `parseTLV`,
`parseSequenceChildren`, `bitString`, `parseTime`, `decodePEM`. Only OID serialization
uses SwiftASN1; this is not wholesale delegation to a strict DER decoder.

The public Data extension supplies append/write UInt32 big endian, offset writes for
UInt32/UInt64 in host/big endian, and corresponding offset reads. Short reads return
zero; writes grow Data. These are convenience operations, not a bounded reader/writer.

`CodeSignerError` cases are `invalidPath`, `invalidMachO`, `signingFailed`,
`certificateError`, `ioError`, each with String context. `MachOParserError` has
`invalidMachO` and `missingSignature`. Foundation/Crypto errors can escape unchanged.

`CodeSigningOptions` publishes `adHoc`, `hard`, `kill`, `checkExpiration`, `restrict`,
`enforcement`, `requireLV`, `hardenedRuntime`, `linkerSigned`, plus arbitrary `rawValue`.
These are written to CD flags; e.g. `checkExpiration` does not cause this library to
validate expiry. `CodeSigningConstants` contains magics, slots, flags, SHA1/SHA256 IDs,
page constants and version 0x20400. `Constants` exposes the extension sets and two rule
maps. `RequirementOpcode` exposes the local expression constants from false/true and
identifier/anchor/hash through logical, certificate and entitlement operations; the
compiler emits only its fixed expression, not a general requirements language parser.

## 5. Complete consumer-to-output signing trace

### 5.1 Inputs and ownership

**Verified:** AppBundleSigner expects an extracted application directory which SideStore
has already prepared. SideSign selects a profile for the main app and its direct
`PlugIns/*.appex`, serializes selected entitlements and writes `embedded.mobileprovision`.
It exports KeyStore to P12, then calls CodeSigner without explicit password, teamID or
options. Defaults are empty password, inferred team and flags `[]`. [S01–S07](#s01), [A01](#a01)

CodeSignKit itself also accepts a loose Mach-O file. It requires a discovered executable
with recognized magic to sign an individual target, but does not validate the whole
bundle/profile contract. A path which exists but has no resolved Mach-O can be skipped
without a signing error; progress is still emitted by the caller loop. No IPA reader,
provisioning model or profile validator exists in its source tree. [C01](#c01), [C03](#c03)

### 5.2 Stage contracts and failures

| Stage / entry                      | Inputs → outputs                                                              | Side effects / error propagation                                                      | Assumption or failure boundary                                                   |
|------------------------------------|-------------------------------------------------------------------------------|---------------------------------------------------------------------------------------|----------------------------------------------------------------------------------|
| SS `signApp`, nested `prepare`     | AppBundle + profiles → URL/XML map, embedded profiles                         | Writes profiles before calling CS; throws/rethrows                                    | First-profile fallback, no exact policy proof                                    |
| CS `CodeSigner.sign`               | Root path + P12 → CMS helper and discovered arrays                            | Root symlink resolution, existence check                                              | Does not prevalidate identity before resource writes                             |
| `collectEmbeddedItems`             | Full tree → deduplicated canonical targets in two depth-sorted buckets        | Reads directory metadata/magic; enumeration failure not separately reported           | Resolving symlinks is not enforcing containment                                  |
| `resolveTarget` / `findExecutable` | File/bundle → executable and optional bundle                                  | Heuristic plist/Bundle/name/child lookup                                              | Missing/unsupported target is silently skipped                                   |
| `signItem` metadata                | Main-root-relative path, target, cert → ID/team/plist bytes                   | Root-level Info.plist read with `try?`; repeated P12 parse for OU                     | Explicit team, else cert OU, else old signature team                             |
| `CodeResourcesBuilder.build`       | Bundle files/rules → dual-digest XML                                          | Whole-file reads/hash work; atomically writes CodeResources before executable signing | Read failures can hash empty; concurrent array writes need testing               |
| Entitlement callback               | Relative target path (`""` for root) → XML String or no entitlements          | Nonthrowing callback; errors must be handled by consumer policy                       | No profile comparison or original entitlement merge in CS                        |
| `MachOSigner.sign`                 | Binary Data + blobs/identity/options → signed Data                            | In-memory transformations; thin/FAT dispatch                                          | Offset/allocation/header assumptions described in §9                             |
| Requirements/XML/DER builders      | IDs/XML → requirement set and slot blobs                                      | No I/O; DER failure omits DER slot                                                    | Bad XML may still be embedded as XML                                             |
| Dummy CD/CMS + SuperBlob           | Placeholder code bytes + slots → required signature size                      | Re-imports identity and performs RSA signing                                          | Uses real dummy CMS, not just length estimation                                  |
| Header update / final CD/CMS       | Padded/truncated code region + rewritten headers → final hash/signature blobs | Rehashes code; second RSA CMS invocation per slice                                    | No final dummy-size equality assertion or independent validity check             |
| `signItem` write                   | Returned Data → executable replacement                                        | `.atomic` file write, best-effort chmod 0755                                          | Atomic per file; prior profiles/resources/nested targets remain on later failure |
| SS/ST return                       | Completed directory → application model / later IPA                           | No CS output verification called                                                      | Model parsing is not signature verification or device acceptance                 |

### 5.3 Execution order

```mermaid
sequenceDiagram
    participant ST as SideStore ResignAppOperation
    participant SS as SideSign AppBundleSigner
    participant CS as CodeSigner
    participant FS as Staged application tree
    participant MS as MachOSigner
    participant CD as CodeDirectoryBuilder
    participant CMS as CMSSigner
    ST ->> SS: signApp(appURL, profiles, progress nil)
    SS ->> FS: Write main and direct extension profiles
    SS ->> SS: Select XML per target and export P12
    SS ->> CS: sign(path, P12, entitlementProvider, progress)
    CS ->> FS: Enumerate and resolve targets
loop Framework and loose targets, then other bundles, then root
CS->>FS: Read metadata and build/write CodeResources
CS->>SS: entitlementProvider(relative path)
SS-->>CS: XML or empty String
CS->>MS: sign(binary bytes, metadata, XML, CMS helper)
loop Each thin slice
MS->>CD: Build dummy directory with special slots
MS->>CMS: Sign dummy directory for size
MS->>MS: Rewrite headers and signature allocation
MS->>CD: Hash final code region
MS->>CMS: Sign final directory
MS->>MS: Assemble final SuperBlob
end
MS-->>CS: Signed binary Data
CS->>FS: Atomic executable write ; best-effort chmod
        CS->>SS: Increment progress callback
end
CS-->>SS: Return or throw
SS-->>ST: Return or rethrow
Note over ST,FS: No post-sign SignatureVerifier call in this path
```

### 5.4 Existing signatures and output

The normal signer does not first call `removeSignature`. Thin rewriting uses the old
LC_CODE_SIGNATURE offset as the code limit when positive, then replaces that signature
region with the newly assembled signature. Old alternate CodeDirectories, requirements,
CMS attributes and XML/DER are not merged into the new SuperBlob. New entitlements
come only from the callback. There is no preservation promise for arbitrary tail data
following an old signature. [C02](#c02)

`MachOSigner.sign` returns Data without filesystem changes. `CodeSigner.sign` writes
into the supplied directory; it creates no staging root, cleanup journal, backup or
IPA. SideSign returns `Void`; SideStore later packages/transfers the changed directory.
No cancellation token or throwing progress callback exists. [C01](#c01), [S01](#s01), [A01–A03](#a01)

## 6. CodeDirectory, hashes and SuperBlob layout

**Verified active path:** MachOSigner builds a single SHA256 primary CodeDirectory per
thin slice. Public builders permit SHA1, but that does not add an alternate SHA1 CD to
the normal output. SuperBlob insertion order is CD, requirements, optional XML, optional
DER, optional CMS. Slot numbers and blobs are separate from the negative special-slot
hash array inside CD. [C02](#c02), [C04](#c04), [C15](#c15), [C19](#c19)

| Element            | Exact generated form                                                                  | Boundary                                                                                 |
|--------------------|---------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------|
| CD header          | Magic `fade0c02`, version `0x20400`, 88 bytes                                         | No scatter/pre-encrypt/linkage structures                                                |
| IDs                | NUL-terminated UTF8 identifier, optional team                                         | Arbitrary strings; no profile/identity consistency check                                 |
| Page hashing       | SHA256 normally; ARM/ARM64 CPU types use shift 14, others shift 12                    | Architecture heuristic, not a target OS compatibility proof                              |
| Code limit         | Old signature offset, else end of named `__LINKEDIT`, else file length; aligned to 16 | Region choice is trusted, not validated against every segment                            |
| Page table         | `ceil(codeLimit / (1 << pageSizeShift))`; hash of each final code page                | Last page hashes its remaining bytes; no streaming interface                             |
| Special slot 1     | Hash of supplied raw Info.plist bytes                                                 | Omitted when unavailable                                                                 |
| Special slot 2     | Hash of full generated requirements-set blob                                          | Compiler limitations apply                                                               |
| Special slot 3     | Hash of raw generated CodeResources XML bytes                                         | No late resource re-read before final write                                              |
| Special slot 5     | Hash of XML entitlement blob including its magic/length header                        | XML supplied by caller                                                                   |
| Special slot 7     | Hash of DER entitlement blob including header                                         | Only if encoding succeeds; slots 4/6 gaps zero-filled                                    |
| Executable segment | Values from named `__TEXT`; MH_EXECUTE gets MAIN_BINARY and ALLOW_UNSIGNED            | No general executable-segment model; flag policy not justified by entitlement inspection |
| SuperBlob          | Header + type/offset records + contiguous children                                    | Counts/offsets/lengths narrowed to UInt32 without a typed size-limit error               |
| CMS slot           | `0x10000` containing BlobWrapper (`fade0b01`)                                         | Absent for ad hoc; `nil` CMS automatically adds CS_ADHOC                                 |

The builder places special-slot hashes in reverse slot order before `hashOffset`, which
points to code slot zero. SHA256 code hashes are full 32-byte digests. `CMSSigner` also
hashes the full CD with SHA256: its messageDigest and Apple CDHashes2 attribute use 32
bytes, while the Apple CDHashes1 XML `cdhashes` array uses the first 20 bytes. Parser
`cdHash()` and `getCDHashes()` return full CD digests rather than consistently exposing
that 20-byte convention. Consumers must name their representation explicitly. [C03–C06](#c03)

`CodeDirectoryBuilder.build` is nonthrowing. It does not enforce a supported hash type,
valid page shift, `0 <= codeLimit <= binaryData.count`, bounded special-slot index or
matching digest lengths. `setSpecialSlotDigest` accepts arbitrary Data; range replacement
can change the serialized layout. Unsupported hash IDs choose a 32-byte header size but
fall back to SHA1 hashing. These permissive public contracts require validation before
being exposed to untrusted caller configuration. [C04](#c04)

`SuperBlobBuilder.addBlob` permits duplicate types and arbitrary bytes; `build` does not
validate magic, child length or duplicate slots. Its legacy requirement helper and
RequirementsBuilder are separate APIs, not evidence that the active requirements
compiler is correct. The legacy addRequirementsBlob ignores commonName and writes
operation0 while commenting it as AND (the public opcode enum defines AND=6); it is
not a validated substitute for the active compiler. [C13–C15](#c13)

## 7. Signing identity, keys and PKCS#12

### 7.1 Certificate parsing and correspondence

`X509Certificate.init` manually walks Certificate/tbsCertificate positions, optionally
skips a context-specific version, extracts serial/issuer/validity/subject/SPKI, and
computes SHA1 (rawDER) for fingerprinting. Some field tags/cardinality and trailing data
are not strictly validated. It extracts CN/OU and readable subject strings; parsing
validity dates does not enforce them. It does not verify the certificate signature,
chain, EKU/key usage, CA/basic constraints, Apple issuer, revocation or trust anchor.
Serial/fingerprint/subject metadata must not be treated as proof of trust. [C10](#c10)

P12 parsing treats the first successfully parsed CertBag as leaf and appends subsequent
certificates as intermediates. It does not use bag localKeyID/friendlyName attributes to
associate certificates with keys or construct/order a chain. Multiple key bags overwrite
the stored key as processed. Import requires some RSA key and certificate but does not
compare RSA public components or perform a challenge signature to prove correspondence.
A mismatched pair can reach CMS construction; failure is not guaranteed at import.
[C06–C08](#c06)

`CodeSigner.signItem` chooses nonempty explicit teamID, otherwise certificate OU, then
old signature team if still missing. It does not check that these agree with profile
team or application identifier. SideSign's `team` property is not passed as CodeSigner
teamID in AppBundleSigner. The fallback can retain stale metadata rather than reject
an incompletely specified identity. [C01](#c01), [S01](#s01)

### 7.2 Import execution and supported encryption

`PKCS12Parser.init` → `parse` unwraps PFX/authSafe, loops ContentInfo/SafeBag entries,
loads certificates and imports a key using `_RSA.Signing.PrivateKey(derRepresentation:)`.
If direct import fails, it tries OCTET STRING children as an inner PKCS#1 key. Unsupported
key formats eventually throw `certificateError`; there is no EC signing path. The used
CryptoExtras safe RSA import imposes its own minimum size checks. [C07](#c07), [D02](#d02)

| Branch                    | Local work                                                           | Delegated primitive / limit                                       |
|---------------------------|----------------------------------------------------------------------|-------------------------------------------------------------------|
| Unencrypted keyBag        | Stores raw PrivateKeyInfo/DER, attempts RSA import                   | CryptoExtras key validation, not cert/key correspondence          |
| Shrouded keyBag           | Parses EncryptedPrivateKeyInfo and decrypts                          | Same import after decryption                                      |
| PBES2                     | Positional PBKDF2 parameters, salt/rounds, encryption scheme/IV      | Locally implemented HMAC loop; CryptoExtras AES-CBC or local 3DES |
| PBES2 AES256              | Derived key 32 bytes                                                 | `AES._CBC.decrypt(... noPadding:false)`                           |
| PBES2 3DES OID            | Derived key 24 bytes                                                 | `TripleDESCipher.decryptCBC`                                      |
| Other PBES2 cipher OID    | Defaults to 16-byte key and AES-CBC instead of rejecting unknown OID | Unsupported-algorithm handling is not strict                      |
| PKCS#12 SHA1 + 3-key 3DES | SHA1 KDF ID1 key24 / ID2 IV8; rounds clamped to at least 1           | Local Triple-DES CBC                                              |
| PKCS#12 SHA1 + RC2-40     | Same KDF, key5 / IV8                                                 | Local RC2 effective bits40 CBC                                    |
| Other outer PBE OID       | Throws unsupported encryption algorithm                              | No general PBE interoperability promise                           |

The local PKCS#12 KDF converts password UTF16 units to big endian with trailing NUL,
expands salt/password to SHA1 block size64, hashes diversifier plus state repeatedly,
and adjusts 64-byte state blocks by repeated digest plus one for additional output.
PBKDF2 uses UTF8 password, U1 = HMAC (salt || big-endian block counter), subsequent HMACs,
XOR accumulation and truncation. The hashes/HMAC are delegated; algorithm selection,
parameter decoding and loop/size policy are local. [C07](#c07)

**Verified limitation:** PFX version and MacData are not validated; the optional third
PFX child is never verified. Parsing success is neither P12 integrity/password proof
nor leaf trust. Unknown SafeBag/content types can be skipped, and permissive parsing
can return only the prefix successfully decoded. [C07](#c07), [C10](#c10)

**Verified limitation:** PBKDF2 PRF is read only from index 3 when four parameters exist.
It therefore misses a PRF at index 2 when optional keyLength is omitted, ignores the
encoded keyLength, and defaults to SHA256 for nil/unknown PRF. Only an explicitly
recognized HMAC-SHA1 OID selects SHA1. RFC8018 defines optional keyLength and default
HMAC-SHA1, so these cases need interoperability fixtures rather than being described
as general PBKDF2 support. The KDF OID and unknown cipher/PRF are not comprehensively
rejected. [C07; RFC8018 in §22]

Rounds, salts, ASN.1 nesting/lengths and aggregate work have no application budget.
Large iteration counts can consume synchronous CPU; integer/length accumulation lacks
a checked error path. Wrong passwords may fail padding/key parsing, but that is not
MacData verification. These are limitations and resource-exhaustion risks; no adversarial
P12 was opened in this task. [C07](#c07), [C10](#c10), [C12](#c12)

### 7.3 Export and sensitive-data lifetime

`PKCS12Builder.build` wraps the supplied certificate as an X509 CertBag. If a key is
provided, it keeps a sequence looking like PKCS#8 or wraps supplied bytes in RSA
PrivateKeyInfo. It then emits plain `keyBag`, data ContentInfos, AuthenticatedSafe and
version3 PFX. There is no key encryption, salt, KDF, MAC, password use or key/certificate
validation. Certificate-only output is possible, though this same parser requires a key
and therefore will not import it as a signing identity. [C08](#c08)

SideSign `PKCS12Parser.create` and `KeyStore.exportP12` forward the password to this
builder. UI/export/password naming does not add protection. Re-import/re-export also
retains only leaf/key, losing an imported chain and bag attributes. This confirms and
extends the prior [SideSign P12 finding](SIDESIGN.md#9-pkcs12--p12--pfx-implementation).
[S02](#s02), [S03](#s03), [C06–C08](#c06)

P12 bytes and password remain stored in CMSSigner. Raw key DER is exposed by the parser;
CSR generation returns PEM/DER key copies. No zeroization, secure-memory container,
Keychain/Secure Enclave integration or task-owned temporary directory is implemented by
CodeSignKit. ARC/Data lifetime is not a secret-erasure guarantee. Runtime code does not
log raw keys in the inspected files; its CLI accepts a password in argv and can print
requested diagnostics. Consumer persistence/logging requires its own policy. [C06–C10](#c06), [C21](#c21)

### 7.4 CSR generation

CSRBuilder generates a fresh RSA2048 key, serializes subject RDNs (country PrintableString,
other fields UTF8String), includes SPKI and empty context-tagged attributes, hashes the
CertificationRequestInfo with SHA256 and signs using PKCS#1 v1.5. It returns request
PEM/DER plus private-key PEM/DER. It performs no issuance or Apple communication.
SideSign CertificateRequest uses organization SideSign/commonName machineName, retains
the generated PEM key and submits the PEM request in the portal flow. [C09](#c09), [S04](#s04), [S09](#s09)

## 8. CMS, ASN.1 and timestamp semantics

### 8.1 Active detached CMS

Each CMSSigner `sign` reparses its P12. It requires leaf and RSA key, hashes CD with
SHA256, constructs contentType=data, signingTime=now, messageDigest, Apple CDHashes1 (XML plist) and CDHashes2
attributes, lexicographically sorts each complete DER attribute,
and signs the DER SET (`31`) of attributes with RSA PKCS#1 v1.5 over SHA256. It embeds
those contents as context tag `[0]` in SignerInfo, identifies signer by issuer/serial,
emits detached SignedData with no eContent, and wraps ContentInfo in a code-signing
BlobWrapper. This SET-vs-context-tag distinction follows RFC5652's signing-input rule;
it is not proof that all other CMS/codesigning requirements are satisfied. [C06, C10; §22]

The certificate set is leaf plus imported additional certs when present. Otherwise it
appends built-in Apple WWDR G3 and Apple root PEMs. These bytes are not selected by
validated issuer matching or verified as a chain for that leaf. Their embedded presence
provides no trust, expiry, revocation or future chain suitability assurance. SideSign's
usual export loses intermediates, making fallback important in that path. [C06–C08](#c06), [S02](#s02)

RSA generation/import/signing/verification is delegated to CryptoExtras; this library
constructs CMS and determines exactly which data/OIDs/attributes are signed. No ECDSA,
RSA-PSS CMS output, multiple signers or alternate-CD CMS policy is implemented in this
path. SHA1 is used for compatibility metadata/resources/legacy KDF, not the normal CMS
signature. `Date()` produces a signing-time assertion, not a trusted timestamp. [C06](#c06)

### 8.2 Local ASN.1 helpers

`ASN1Helper.parseTLV` supports a one-byte tag and definite length; it does not implement
strict DER canonical-length/integer/tag validation. Indefinite length is rejected;
large length fields, negative offsets and arithmetic bounds are not comprehensively
checked. `parseSequenceChildren` parses a content buffer, not the enclosing SEQUENCE,
and silently stops on a failing child. Callers must unwrap the outer TLV themselves.
`encodeOID` drops unparseable components via compactMap, returns empty Data on OID
construction failure and uses `try!` for serialization. [C10](#c10)

`integer(Int)` assumes nonnegative input: negative input leaves an empty byte array
then accesses its first element. `integer(data:)` normalizes a positive unsigned value,
not arbitrary signed ASN.1 INTEGERs. SET wrapping does not itself sort elements; the CMS
caller explicitly sorts signed attributes. PEM decoding strips boundary lines and uses
ignoreUnknownCharacters, without enforcing the requested PEM label. These are helper
contracts, not a complete ASN.1/X.509 validation layer. [C10](#c10), [S05](#s05)

### 8.3 Optional timestamp API

`TimestampAuthorityClient.createRequestData` declares SHA256 messageImprint, supplied
digest bytes and certReq=TRUE. It adds no nonce and does not check digest length.
`fetchTimestampToken` POSTs using URLSession.shared, checks a non-200 HTTP response and
empty body, then delegates extraction. Defaults use HTTP Apple/DigiCert TSA URLs and a
10-second timeout. No CodeSigner/MachOSigner call to this helper was found. [C17](#c17)

**Verified implementation limitation:** `extractTimeStampToken` passes the complete
response to `parseSequenceChildren`. For a normal single outer TimeStampResp SEQUENCE,
that returns one item (the envelope), then `children.count >= 2` fails. It does not first
unwrap that sequence as other helpers do. Even if given pre-unwrapped content, the
implemented checks do not verify token signature/trust, messageImprint or nonce against
the request. RFC3161 describes these response bindings. Network/token interoperability
was not tested. [C10,C17; §22]

CMSSigner accepts caller-provided token bytes as an unsigned timestamp attribute without
validating them or arranging a TSA request over its actual signature value. The high-level
signing API exposes no timestamp parameter. Optional availability is not an operational
secure-timestamp pipeline. [C01](#c01), [C02](#c02), [C06](#c06), [C17](#c17)

## 9. Mach-O parsing, rewriting and compatibility

### 9.1 Parser contracts

`MachOParser` recognizes thin32/64 and FAT32/64 magics, with byte swapping. URL reads
use mappedIfSafe. `getThinBinaryData` reads FAT64 offsets/sizes with UInt64, prefers
CPU_TYPE_ARM64, otherwise the first available slice. Metadata/blob APIs generally work
on that one slice; `architectures()` enumerates CPU labels separately. There is no
cross-slice identity/entitlement consistency guarantee. [C03](#c03)

Executable lookup checks root and Contents Info.plist, Foundation Bundle, common binary
locations (including Contents/MacOS and framework Versions), bundle basename and immediate
Mach-O children. The CFBundleExecutable path and canonical symlink destination are not
restricted to remain within the bundle. A candidate URL is not a complete structure
validation; `isMachOBinary` checks magic only. [C01](#c01), [C03](#c03)

Blob extraction locates LC_CODE_SIGNATURE and its primary indexed child. It checks some
upper bounds but not every load command's minimum/positive/full cmdsize, declared
SuperBlob total length, child minimum length, matching child magic or duplicate slots.
Some arithmetic computes UInt32 sums after a wider guard and can overflow. Malformed
input can produce partial metadata, default zeros, thrown errors or traps depending on
path; the nonthrowing APIs are not a hostile-input safety guarantee. [C03](#c03), [C18](#c18)

Certificate discovery is a bytewise heuristic scan for SEQUENCEs with a nested SEQUENCE
and sizes 200–8192 bytes, not parsing SignedData's CertificateSet and authenticated
signer identity. `x509Certificates` merely reparses matches. Requirements payload is
UTF8-decoded, not a requirements decompiler. [C03](#c03)

Diagnostic limitations used by SideStore:

- `segments()` fields named offset/size read **vmaddr/vmsize**, not fileoff/filesize.
- `linkedLibraries()` handles LC_LOAD_DYLIB, not the entire weak/re-export/upward command
  family; entryPoint reads LC_MAIN rather than every historical entry mechanism.
- `platformType()` maps numeric values 6–9 incorrectly: it reports iOS/tvOS/watchOS
  simulators/Mac Catalyst, where Apple's loader enum is Mac Catalyst/iOS simulator/tvOS
  simulator/watchOS simulator. visionOS values are not recognized. [Apple loader.h, §22]
- Architecture labeling has a small CPU/subtype map; arm64e matching is not a full
  capability-bit interpretation. `isEncrypted()` reports cryptid; signing does not use
  it to reject or decrypt encrypted App Store executables.

These are actual parser behavior, not proof of SideStore accepting or correctly
installing every diagnostic result. [C03](#c03), [A04–A08](#a04)

### 9.2 Thin signing algorithm

1. Dispatch by magic; infer 32/64 header and endian swap. Minimum initial guard is 28
   bytes even for 64-bit input.
2. Walk declared load commands, recording named `__TEXT`, `__LINKEDIT` and signature
   command positions. Field-specific command bounds are incomplete.
3. Choose/alignment-pad codeLimit (§6), build requirements and optional XML/DER blobs,
   and set hash/flag/segment metadata.
4. Build dummy CD from zero code bytes and real special-slot inputs, then sign that
   dummy CD with CMS to estimate total signature size; align signature reservation16.
5. Keep prefix through min (codeLimit, file count), pad to codeLimit, update named
   `__LINKEDIT` file size/VM size (VM aligned4096) and update existing signature command.
6. If missing LC_CODE_SIGNATURE, write a new 16-byte command at header+sizeofcmds and
   increase command count/size if those 16 bytes fit in Data. It checks file bounds,
   not whether that space is unused header padding or overlaps a section. If it does
   not fit, there is no explicit insertion failure before signature append.
7. Recompute CD against the modified binary, sign final CD, assemble and append the
   final SuperBlob/padding. Return Data. [C02](#c02), [C04](#c04), [C06](#c06), [C13](#c13), [C15](#c15)

This does not relocate sections or comprehensively validate all file ranges. It can
trust an old signature offset before meaningful tail data, a linkedit end inconsistent
with the file, or insufficient header slack. **Inferred risks:** truncation/overwriting
of code or data, misleading signature allocation, large padding allocation and process
traps. No corrupted application was produced or installed to validate those scenarios.
The dummy/final CMS sizes are not asserted equal; ordinary RSA length is fixed but that
is not a general sizing proof for every supported metadata/token configuration. [C02](#c02)

### 9.3 Universal binaries and stripping

| Operation             | FAT32                                                | FAT64                                                                        | Assurance boundary                                                              |
|-----------------------|------------------------------------------------------|------------------------------------------------------------------------------|---------------------------------------------------------------------------------|
| Parser selected slice | 20-byte entries / UInt32 fields                      | 32-byte entries / UInt64 offset and size                                     | Incomplete table/range/overflow validation                                      |
| Signing               | Re-signs each slice, rebuilds aligned payloads/table | Explicit 64-bit offset/size writes present                                   | Alignment power/total sizes/Int conversion need budgets; no architecture policy |
| Verification          | Iterates entries, accumulates errors                 | Uses 32-byte stride but reads offset32 at +8 and size32 at +12               | Incorrect FAT64 layout; result cannot establish FAT64 validity                  |
| Signature removal     | Rebuilds stripped slices                             | Reserves 32-byte entries but reads/writes FAT32 offset/size/alignment fields | Not reliable FAT64 stripping                                                    |

FAT verifier also does not require a positive architecture count; an empty iteration
can return an error-free result. Signing alignment uses `1 << alignmentPower`, with no
bounded allocation policy or complete overlap/overflow validation. [C02](#c02), [C03](#c03), [C16](#c16)

Thin removal requires at least32 bytes even for a 28-byte 32-bit header. It removes the
signature load command, shifts remaining commands and clears trailing command bytes,
and truncates at signature dataoff when inside the file. It does not prove the signature
was the last data or repair all linkedit metadata. Removal is not a reversible restoration
of arbitrary original binaries. `CodeSigner.removeSignature` also deletes resource seals,
can suppress deletion errors and recurses separately from the normal replacement path.
[C01](#c01), [C02](#c02)

### 9.4 Supported shape versus demonstrated compatibility

| Shape                               | Verified implementation                             | Remaining limit                                                                                                                          |
|-------------------------------------|-----------------------------------------------------|------------------------------------------------------------------------------------------------------------------------------------------|
| ARM64, ARM, x86 thin                | Magic/endian/header branches and page heuristic     | arm64e/older CPUs/OS versions not device-tested                                                                                          |
| Multiple segments                   | Code region page hashing, named TEXT/LINKEDIT edits | Not a general segment relocation/all executable ranges model                                                                             |
| Existing signatures                 | Replaces old region/selected metadata               | Alternate CDs, unknown blobs and trailing content not preserved                                                                          |
| Frameworks/dylibs/appex             | Discovered recursively and signed                   | Broader discovery is not per-target provisioning                                                                                         |
| Nested apps/XPC/test/plugin bundles | Recognized by extension sets                        | Global order/profile/entitlement coverage not guaranteed                                                                                 |
| Resource-only bundles               | Target signer returns without separate signature    | Parent recursively hashes contents; standalone verification can be permissive                                                            |
| macOS Contents/versioned frameworks | Lookup includes those paths                         | signItem only reads root Info.plist, writes root seal and skips executable by root-relative basename; full layout compatibility unproven |
| Symlinks                            | Canonical target resolution/deduplication           | Not faithful link sealing or root confinement                                                                                            |
| Large binary/application/IPA        | In-memory binary and whole-file resource hashing    | UInt32 CD/signature fields, copies/parallel work, no IPA handling or size budgets                                                        |
| Encrypted executable                | Diagnostic cryptid detection                        | No decrypt/reject policy in signer                                                                                                       |

## 10. Entitlements and requirements

### 10.1 XML and DER

CodeSigner asks the provider once for each resolved target. Empty String becomes nil;
nonempty XML bytes are wrapped directly in `fade7171`. The signer separately tries
`DEREncoder.encodePlistXML`, requiring a plist dictionary, and wraps successful output
in `fade7172`. A failed DER conversion does not throw: the XML blob can still be signed
without DER. There is no API for independently supplying a validated DER entitlement
map to the normal coordinator. [C01](#c01), [C02](#c02), [C11](#c11), [C15](#c15)

DEREncoder supports Bool, NSNumber through Int64, String UTF8, Data OCTET STRING, arrays
as SEQUENCE and dictionaries as DER-sorted SETs of key/value sequences. Unsupported
values return nil. Floating NSNumber values can be reduced to int64 rather than rejected;
unsupported plist types such as Date have no encoding branch. Exact XML/DER semantic
agreement is not checked. [C11](#c11)

**Verified implementation limitation:** TRUE emits `01 01 01`; false emits `01 01 00`.
X.690 §11.1 requires DER TRUE's content octet to be FF. This is a canonical encoding
mismatch; acceptance by Apple's entitlement decoder on each target OS is **Unverified**.
The upstream `encodeBoolean` test asserts the same `01` TRUE, so passing that test would
not close this question. No tests were executed here. [C11,T04; §22]

### 10.2 Provisioning ownership and routing

| Concern                                         | CodeSignKit behavior                                           | SideSign behavior / required caller policy                                                            |
|-------------------------------------------------|----------------------------------------------------------------|-------------------------------------------------------------------------------------------------------|
| Original entitlements                           | Not preserved or merged by signer                              | SS reads original XML through MachOParser                                                             |
| New entitlement values                          | Encodes caller XML verbatim; no capability rules               | SS starts from profile map and filters by original key presence                                       |
| Application/team IDs                            | CD ID from Info.plist/filename; team from argument/cert/old CD | SS profile values retained for mandatory keys; no CS cross-check                                      |
| Keychain groups                                 | No key-specific handling                                       | SS replaces original group prefix through first dot with profile team                                 |
| App Groups                                      | Generic plist key/value only                                   | SS retains profile value when original key exists; no value-level CS authorization                    |
| Extension mapping                               | Receives relative paths; unaware of profiles                   | SS prepares main/direct appex; extension/descendant/basename match precedes framework/dylib empty XML |
| Unsupported capability                          | Not rejected as unauthorized                                   | SS filtering is not full authorization validation                                                     |
| Profile bytes                                   | Ordinary resource data if present                              | SS writes main/direct appex profiles before CS                                                        |
| Wildcards/device/expiry/certificate association | No profile model or validation found                           | Must be proved by consumer; first-profile fallback is not proof                                       |

A framework or loose binary inside a matched extension can receive that extension's
XML because SideSign checks extension ancestry before framework/dylib cases. A recognized
nested app beyond its direct appex preparation may instead receive main-app XML through
the descendant fallback without its own matching profile. Recursion is not a valid
provisioning plan. The exact prior SideSign analysis remains
in [§§12–14](SIDESIGN.md#11-entitlement-transformation-and-callback-routing).
[S01](#s01), [S07](#s07), [C01](#c01), [C03](#c03)

### 10.3 Active requirements compiler mismatch

MachOSigner calls `RequirementsCompiler.compileDesignatedRequirement`, which combines
identifier AND AppleGenericAnchor, optionally AND certificate subject.OU. It writes an
expression-form blob, then its requirements-set wrapper writes **type1**, while its
comment calls that designated. Apple's `SecRequirementType` defines host=1 and
designated=3. The legacy `RequirementsBuilder` uses type3 but is not this execution
path. [C02,C13,C14; Apple CSCommon.h, §22]

For the OU condition, compiler writes **match operation0**, commented matchEqual, and
then a counted team string. Apple's `MatchOperation` defines exists=0 (no value) and
equal=1. Thus the encoded expression is not the claimed OU equality expression. These
constant mismatches are Verified from implementation and primary definitions; parser/
OS rejection or exact evaluation consequences require independent requirements tests.
The library's own verifier does not evaluate requirements at all. [C13,C16; Apple requirement.h, §22]

## 11. Resource sealing and nested signing

### 11.1 CodeResources algorithm

Builder recursively enumerates files, resolves canonical paths, and keeps entries within
the canonical root prefix. It skips the current root `_CodeSignature` directory and
its own executable only when the relative path equals the supplied executable basename.
Directories are not hashed. It collects candidate paths before hashing and reads each
file with alwaysMapped, then ordinary Data, then **empty Data** on both failures. SHA1
and SHA256 are computed, using concurrentPerform and one optional result-array slot
per candidate. [C05](#c05)

Weighted regular-expression rules determine omit/optional independently for files and
files2. Greatest weight wins; invalid patterns disappear via compactMap and equal-weight
rule order inherits dictionary iteration. Unmatched files are included. `files` holds
SHA1 bytes or hash/optional dictionaries; `files2` holds hash2/optional dictionaries;
rules/rules2 are serialized too. Defaults omit Info.plist/PkgInfo in files2 (Info.plist
has CD slot1), omit DS_Store, mark localized files optional and omit locversion.plist.
`embedded.mobileprovision` is not excluded; the separate provisionprofile rule is not
a profile parser. [C05](#c05), [C20](#c20)

This is flat recursive file hashing, not a nested-code requirement/CDHash resource
entry implementation. Parent resources can include nested executable/seal bytes. No
symbolic-link target record is emitted: resolving changes path identity, an inside-root
alias can collapse/duplicate paths, outside-root entries are skipped and file reads
follow links. There is no complete versioned-framework link-sealing policy. [C05](#c05)

**Potential risk requiring validation:** concurrent mutation of the same Swift Array
from concurrentPerform closures is not synchronized by a lock/actor or an unsafe buffer
with an explicit lifetime contract. Distinct logical indices alone do not establish
safe Array mutation/COW/exclusivity behavior. Run Thread Sanitizer before asserting
parallel hashing safety. No race was demonstrated here. [C05](#c05)

### 11.2 Nested target order

Discovery canonicalizes/deduplicates paths, collects framework/bundle/kext directories
and dylib/so/other magic-recognized files in one bucket; other recognized code bundle
directories (including app/appex/xpc/xctest) go in the second. Each bucket sorts deepest
first, then all first-bucket targets are processed before all second-bucket targets and
root. Same-depth order is unspecified. Directory enumeration does not skip descendants
of recognized bundles, so their executables can also be loose targets and be signed
again later through their enclosing bundle. [C01](#c01), [C20](#c20)

```mermaid
flowchart TD
    Tree["Full tree enumeration, canonical path deduplication"] --> F["Frameworks, bundle/kext and loose binaries"]
    Tree --> B["Other recognized bundle directories"]
    F --> FD["Depth descending within first bucket"]
    B --> BD["Depth descending within second bucket"]
    FD --> RunF["Sign all first-bucket targets"]
    RunF --> RunB["Then sign all second-bucket targets"]
    BD --> RunB
    RunB --> Main["Finally root application"]
    Main --> Output["Changed directory; no automatic verification"]
```

This fits common app → appex → framework shapes but is not a single postorder graph
for every nesting. **Inferred:** a non-framework code bundle inside a framework-like
container could change after that parent's flat resource seal is produced. Likewise,
repeated target signing affects progress counts and work. Validate supported shapes and
reject unsupported cross-category nesting rather than advertise arbitrary recursive
bundle correctness. Pure resource targets return early; the parent still hashes their
files. [C01](#c01), [C05](#c05)

## 12. Verification coverage and failure semantics

`SignatureVerifier` is independent of the signing entry point, but shares its parser,
ASN.1 helpers and crypto assumptions. It returns accumulated errors/warnings and a
Boolean; it is not an independent validation implementation. [C16](#c16)

| Check                   | Implemented                                                                           | Missing or permissive behavior                                                                                      |
|-------------------------|---------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------------|
| Thin code pages         | CD magic/minimum length, per-declared-slot SHA1/SHA256 hashes                         | No exact page count/full code-range coverage contract; loop can stop at codeLimit                                   |
| CD/CMS binding          | SHA256(CD) compared with signed messageDigest                                         | Algorithm OIDs/attribute cardinality/contentType not comprehensively enforced                                       |
| RSA CMS                 | Reconstructs signed attrs SET, imports embedded signer SPKI, PKCS#1 v1.5 verification | No external trust anchor; cert selection issuer/serial else first cert                                              |
| Ad hoc                  | Missing CMS allowed when CD CS_ADHOC is set                                           | This is no signer identity/provisioning assurance                                                                   |
| Special slots           | **Not validated against companion blobs/files**                                       | Info.plist, requirements, CodeResources, XML and DER not bound back to CD                                           |
| Resources               | Reads files2 hash2 entries and compares present readable files                        | Added/unlisted files ignored; v1/rules/optional semantics not fully enforced; read/parse failures can escape errors |
| Resource-only directory | May check readable CodeResources entries                                              | No executable + missing/malformed seal can leave errors empty and isValid true                                      |
| Deep traversal          | Recognized descendants/loose Mach-O, recursive calls with deep false                  | Same discovery/format assumptions; not provisioning completeness                                                    |
| FAT                     | Aggregates slice verification                                                         | FAT64 wrong fields; zero-count success possible (§9)                                                                |
| Requirements            | **Not evaluated**                                                                     | CLI's satisfies-designated-requirement text overstates checks                                                       |
| Certificate policy      | **Not implemented here**                                                              | No chain signature/trust, validity, revocation, EKU or Apple issuer policy                                          |
| Provisioning            | **No profile validation found**                                                       | Device/team/app/certificate/entitlement compatibility not established                                               |
| Strict                  | Parameter forwarded                                                                   | No semantic strict branch found                                                                                     |
| Timestamp               | **Not verified**                                                                      | No token trust/imprint/time validation                                                                              |

The resource manifest is read from disk without comparing its bytes with CD slot3.
Consequently the listed-file check is not an authenticated bundle seal check. Unchecked
manifest keys are appended as paths without canonical containment enforcement. Missing
listed resources produce errors in relevant branches, but unreadable data and malformed
plist branches are not consistently fail-closed. These facts support a verified
coverage limitation; an exploit was not exercised. [C16](#c16)

A nonthrowing method can still trap through unchecked subdata/arithmetic/shift/Data
operations. Empty warnings do not mean all relevant policies were checked. Success from
this verifier must be represented as limited implemented-check success, never full
Apple installation eligibility. [C03](#c03), [C16](#c16), [C18](#c18)

## 13. Errors, recovery, memory and platform behavior

| Area                | Verified implementation                                                                               | byStore consequence (Inferred recommendation)                                               |
|---------------------|-------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------|
| Mutations           | CodeResources and executable use separate atomic writes; chmod/create/delete errors partly suppressed | Per-file atomicity is not a transaction; stage a whole disposable tree                      |
| Failure             | First thrown error stops coordinator, leaving earlier profiles/resources/nested signatures            | Do not retry on partially changed canonical source; rebuild staging from immutable input    |
| Error types         | String-context CodeSignerError plus parser/Foundation/Crypto errors                                   | Preserve cause, target path, phase and recoverability in a typed adapter report             |
| Cancellation        | No token/checkpoint; progress is nonthrowing no-argument closure                                      | Cooperative cancellation must be added at a controlled boundary; no hard abort mid-publish  |
| Progress            | One callback per discovered item/main, even if signItem skipped                                       | Report planned unique executable work, not callback count as verified-signature count       |
| Memory              | Binary Data, copied slices, dummy zero code region, final copies, special/CMS blobs                   | Measure peak RSS on device; set input/total work budgets                                    |
| Resource hashing    | Concurrent whole-file mapped/read fallback plus digest/result arrays                                  | Mapping is not bounded streaming; cap concurrency/size and fail on read errors              |
| Crypto work         | P12 reparse for leaf lookup and each dummy/final CMS                                                  | Repeated KDF/decrypt/RSA work; validated identity session could avoid redundant import      |
| Unsafe operations   | Data integer reads use loadUnaligned and upper-bound checks                                           | Alignment handled; missing negative/overflow/range checks still cause traps                 |
| Legacy ciphers      | Swift table-driven RC2/3DES CBC, full PKCS7 padding-byte checks                                       | No constant-time claim; independent vectors/timing/backend audit needed                     |
| Filesystem TOCTOU   | Enumerate, resolve, later read/write without descriptor-based stable containment                      | Stage with rejected external links and immutable input permissions                          |
| Temporary storage   | Coordinator creates no isolated temp root; `.atomic` delegates per-file replacement to Foundation     | Caller owns directory permissions, lifetime, cleanup and output publication                 |
| Concurrency         | Mutable builders/classes not actor isolated; TSA unchecked Sendable                                   | Serial ownership per job; audit resource array concurrency separately                       |
| Platforms           | Manifest floors iOS14/macOS11/tvOS14/watchOS7/visionOS1, tools5.9                                     | Dependency manifests require newer tooling (SwiftASN1 tools6.0); no build was attempted     |
| Non-Darwin TSA      | FoundationNetworking plus continuation dataTask shim                                                  | Not a cancellation-aware signing engine; Linux source paths do not prove full compatibility |
| Runtime native code | CryptoExtras RSA/AES BoringSSL; Darwin Crypto hash/HMAC can re-export CryptoKit                       | Complete native attack surface is broader than CodeSignKit Swift source                     |

No library-owned secret temporary file, external codesign subprocess or Security import
was found in `Sources/`. External clang/openssl/codesign invocations belong to test
fixtures; CLI filesystem operations are separate optional product behavior. There is
no standalone device, Apple auth, provisioning network or IPA execution in the library.
The TSA is the isolated optional network surface. [C01–C21](#c01), [T08](#t08), [D01–D04](#d01)

## 14. Security findings and classification

All rows are source-backed observations unless marked Inferred/Unverified. Severity is
an adoption/testing priority, not an exploited-vulnerability score. **Verified
vulnerability: none established by this audit.**

| ID / priority | Classification                      | Evidence and effect                                                                                                         | Required closure                                                                |
|---------------|-------------------------------------|-----------------------------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------|
| F01 / P0      | Verified implementation limitation  | Export password unused; plain keyBag, no MacData (C08,S02)                                                                  | Define encrypted/integrity-protected transfer or avoid P12 persistence/export   |
| F02 / P0      | Verified implementation limitation  | Import ignores MacData, first cert/last processed key, no key-cert correspondence (C07)                                     | Strict import/authentication and explicit matching identity                     |
| F03 / P0      | Verified implementation limitation  | Verifier omits special slots, requirements, provisioning and trust; strict inert (C16)                                      | Independent complete verification; exact policy report                          |
| F04 / P0      | Potential risk requiring validation | Incomplete Mach-O/ASN.1 range/arithmetic checks, UInt32 narrowing, unbounded shifts/counts/KDF rounds (C02–C04,C07,C10,C18) | Bounded parsers, negative corpus, subprocess fuzzing and memory/work budgets    |
| F05 / P0      | Potential risk requiring validation | LC_CODE_SIGNATURE insertion does not prove header slack; old offset truncation can discard tail (C02)                       | Structural preconditions and preservation tests against external parser         |
| F06 / P1      | Verified implementation limitation  | FAT64 verifier/remover use FAT32 fields (C02,C16)                                                                           | Reject unsupported path or repair and validate each slice independently         |
| F07 / P1      | Verified implementation limitation  | DER TRUE=01; test codifies it (C11,T04)                                                                                     | Canonical vectors + Apple entitlement comparison; actual OS behavior unverified |
| F08 / P1      | Verified implementation limitation  | Active requirements type1/match0 contradict designated/equal definitions (C13)                                              | Byte-level reference vectors and independent requirement evaluation             |
| F09 / P0      | Potential risk requiring validation | Target symlink/CFBundleExecutable escape not confined; verifier resource paths not confined (C01,C03,C16)                   | Canonical staging-root policy, path/link/TOCTOU tests                           |
| F10 / P1      | Verified implementation limitation  | Resource read failure hashes empty data; failed/malformed verification branches may omit errors (C05,C16)                   | Throw on every required read/parse failure; authenticate manifest               |
| F11 / P1      | Potential risk requiring validation | Shared Swift Array mutated during concurrentPerform (C05)                                                                   | TSan/stress validation or explicit safe storage/ownership                       |
| F12 / P1      | Verified implementation limitation  | P12 PBKDF2 optional PRF/default handling and unknown cipher fallback (C07)                                                  | RFC vectors, reject unknown algorithms, bounded parser                          |
| F13 / P1      | Verified implementation limitation  | Individual writes, no bundle rollback or cancellation (C01)                                                                 | Disposable staging + atomic publish/recovery contract                           |
| F14 / P1      | Verified implementation limitation  | Timestamp helper fails normal outer envelope; no imprint/trust validation (C17)                                             | Exclude initially; independent RFC3161 implementation/tests if needed           |
| F15 / P1      | Potential risk requiring validation | Two category order is not arbitrary-tree postorder; nested executables may be repeated (C01,C05)                            | Explicit target graph and supported-shape validation                            |
| F16 / P1      | Verified implementation limitation  | X509/CMS chain embedding is not certificate validation; fixed fallback unrelated to leaf matching (C06,C10)                 | Explicit trust/usage/expiry/profile/correspondence checks                       |
| F17 / P2      | Verified implementation limitation  | Parser platform6–9 wrong, VM offsets labeled as offsets, requirements not decompiled (C03)                                  | Diagnostic corrections before using metadata for policy                         |
| F18 / P1      | Unverified behavior                 | iOS XML/DER acceptance, page/segment flags, resource/nested compatibility and actual installation                           | Independent tool + authorized physical-device acceptance matrix                 |
| F19 / P1      | Potential risk requiring validation | Raw keys/password/Data copies retained, no erasure/secure storage contract (C06–C10)                                        | Secret lifetime/storage review; no keys in diagnostic artifacts                 |

Absence of a check at this layer does not prove the entire SideStore product lacks every
related safeguard. Consumer certificate status checks exist; they do not fill the
CodeSignKit signature-verification gaps or supply a universal cert/key/profile proof.
[§16](#16-sidestore-integration)

## 15. SideSign integration matrix

All SS paths below are relative to the pinned SideSign checkout. Imports, type
re-exports, aliases, constructors and consumer functions were searched, then the call
bodies were followed. A namespace-sharing import is not automatically an invocation.
The last column is a proposed byStore scope decision, not a measured removal result.

| CS API                                         | SS consumer file / function                                                                               | Purpose and input → output                                                          | Error handling / dependencies                                                        | Initial byStore relevance                                                  |
|------------------------------------------------|-----------------------------------------------------------------------------------------------------------|-------------------------------------------------------------------------------------|--------------------------------------------------------------------------------------|----------------------------------------------------------------------------|
| `CodeSigner.sign`                              | `Sources/CodeSigning/CodeSignerAPI.swift`, `AppBundleSigner.signApp` [S01](#s01)                          | Prepared app + exported leaf/key P12 + path/XML closure → changed app directory     | Rethrows; profile/plist writes occur first; default team/password/options            | Required signing boundary for install/full resign if reused                |
| `MachOParser.entitlements(at:)`                | `Sources/Models/AppBundle.swift`, `loadEntitlementsString` [S07](#s07)                                    | App executable XML → cached original entitlement map                                | `try?` becomes empty String/map; XML-only view                                       | Required only if original capabilities are read; failures must be explicit |
| Parser diagnostics                             | Same file, `dumpMachOInfo` [S07](#s07)                                                                    | Executable → architectures/platform/minOS/encryption/team/cert/library/segment text | `try?` and fallback text; certificate model via SideSign extension                   | Optional diagnostics; does not validate signing                            |
| `PKCS12Parser.init` and exposed cert/key       | `Sources/Certificates/PKCS12Parser.swift`, `extract` [S02](#s02)                                          | P12/password → first cert DER and key DER                                           | Wraps as CertificateError.pkcs12ImportFailed; parser enforces key/cert presence only | Identity import conditional on byStore transfer format                     |
| `PKCS12Builder.build`                          | Same file, `create` [S02](#s02)                                                                           | PEM/DER-normalized cert/key/password → unencrypted PFX                              | Wraps export failure; password protection absent below façade                        | Current sign path needs representation; secure export must be redesigned   |
| `X509Certificate` / adapters                   | `Sources/Models/KeyStore.swift`, init/export/dynamicMember [S03](#s03)                                    | Identity bytes ↔ stored certificate model + raw key + optional password             | Import errors mapped to decryptionFailed; equality serial+key                        | Identity model needed; avoid treating serial as full identity proof        |
| `CSRSubject`, `CSRBuilder.generate`            | `Sources/Models/CertificateRequest.swift`, init [S04](#s04)                                               | machineName → fresh RSA2048 key + request PEM                                       | Logs error/rethrows Crypto errors; portal issuance is outside CS                     | Needed if byStore creates new signing certificates; not for every sign     |
| `ASN1Helper.decodePEM`, `X509Certificate.init` | `Sources/Certificates/CertificateParser.swift`, extractDER/extractX509/parseCertificate [S05](#s05)       | PEM/DER → bytes or readable cert metadata                                           | Optional nil; requested boundaryKeyword not enforced                                 | Metadata parsing useful; trust requires separate component                 |
| Re-exported `X509Certificate`                  | `Sources/Models/X509Certificate.swift`, extensions [S06](#s06)                                            | CS raw model → portal metadata, names/dates/legacy init/data                        | Missing dates map to distantPast; no trust policy introduced                         | Can replace with independent validated DTOs                                |
| Typealias and `ASN1Helper.parseTLV`            | `Sources/Compatibility.swift`, ALTX509Certificate/KeyStore extensions/Data.isPKCS12 [S08](#s08)           | Legacy names; `isPKCS12` checks only first TLV tag=SEQUENCE                         | Broad format sniff can misclassify arbitrary ASN.1; p12Data can suppress errors      | Compatibility aliases optional; strict import required                     |
| Certificate model                              | `Sources/DeveloperPortal/Certificates.swift`, fetch/add/revoke [S09](#s09)                                | Portal cert bytes/metadata + generated key → X509Certificate/KeyStore               | Portal parse/missing-key errors; no CS chain validation                              | Acquisition/reuse conditional, separate from local signer                  |
| Certificate signatures in public types         | `DeveloperPortalAPI.swift`, `DeveloperPortalResponses.swift`, `ProvisioningProfile.swift` [S10–S12](#s10) | Certificate result arrays, response and profile developer-certificate metadata      | Uses SS X509 adapters; does not invoke code signing                                  | Relevant DTOs, no reason to expose whole CS public surface                 |
| Import with no concrete CS symbol use          | `Sources/Models/InfoPlistParser.swift` [S13](#s13)                                                        | Plist I/O; import alone                                                             | Foundation operations                                                                | Does not establish required CS dependency                                  |
| Raw/coordinator signing                        | `CLI/CommandHandler.swift`, `handleSign` [S14](#s14)                                                      | P12/XML and target → CS coordinator or CMSSigner + MachOSigner Data/write           | Throws; separate from iOS AppBundleSigner call path                                  | Exclude CLI initially                                                      |
| `SignatureVerifier.verify`                     | Same file, `handleVerify` [S14](#s14)                                                                     | URL/deep/strict → limited result + console output                                   | Reports errors; strict does not strengthen CS checks                                 | Do not use as sole acceptance gate                                         |
| Parser lookup/inspection                       | Same file, `handleDisplay` [S14](#s14)                                                                    | File/bundle → metadata/entitlements/requirements                                    | Optional/throw handling and console diagnostics                                      | Optional developer tool                                                    |
| `CodeSigner.removeSignature`                   | Same file, `handleRemoveSignature` [S14](#s14)                                                            | Target → stripping operation                                                        | Throws; coordinator's deep default applies                                           | Exclude standalone stripping unless explicitly needed                      |
| P12/CSR APIs                                   | Same file, `handleP12`, `handleCSR` [S14](#s14)                                                           | Import/export or new key/request files                                              | SS P12 adapter or direct CSR builder; file I/O                                       | Exclude CLI; underlying acquisition/identity work remains conditional      |

`Sources/Models/X509Certificate.swift` uses `@_exported import struct
CodeSignKit.X509Certificate`, so consumer names such as ALTX509Certificate and members
added by SS are still this CS model. Explicit CodeSignKit import sites comprise twelve
SS source files plus the CLI; the X509 re-export is an additional site. This includes
InfoPlistParser's unused import. Public type-bearing response/profile files are usage
of the model, not proof of signature/certificate validation. [S01–S15](#s01)

**Not found in SS library/app integration:** direct use of signAdHoc, timestamp client,
public low-level builders, standalone removal or SignatureVerifier acceptance. The CLI
does use verification/removal/raw signing. Low-level builders remain internal dependencies
of normal signing even where neither consumer names them directly; they cannot be
removed merely because an import search finds no consumer call. [C01–C21](#c01), [S01](#s01), [S14](#s14)

## 16. SideStore integration

### 16.1 Direct versus mediated operations

| ST consumer                                                                        | CS API or mediated path                                                                                                                 | Contract / error handling                                                                                                  | Initial scope                                                             |
|------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------|----------------------------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------------|
| `ResignAppOperation` [A01](#a01)                                                   | `ALTSigner` = SS AppBundleSigner → CodeSigner                                                                                           | ST patches bundle IDs/plists/entitlement-related metadata; signer mutates staged directory; errors propagate; progress nil | Install and full resign                                                   |
| `PipelineStepDefinition`, `RefreshAppOperation` [A02](#a02), [A03](#a03)           | No CS signing call on normal refresh                                                                                                    | Renew profiles → Minimuxer installProvisioningProfiles; no new CD/CMS/IPA                                                  | Refresh must stay a separate profile-only path where sufficient           |
| `CertificateManager.readBinaryCertificate` [A04](#a04)                             | `MachOParser(url:)`, `x509Certificates`                                                                                                 | Heuristic embedded cert extraction then subject-name filtering of CA-like entries; `try?`/nil                              | Identity continuity requires a stronger authenticated association         |
| `Shared/Extensions/Bundle+AltStore.swift`, `appGroups` [A05](#a05)                 | `MachOParser.entitlements(at:)`                                                                                                         | XML plist App Groups array cached by executable mod date; failure returns []                                               | Needed if adapting app-group discovery; no entitlement authenticity proof |
| `MachOResourceViewer.loadMachO`, body, `generateDumpText` [A06](#a06)              | Parser init, architectures/platform/minOS/encryption/IDs/entry/CD hashes/certs/entitlements/libraries/segments; `X509Certificate(der:)` | Optional metadata and `try?`, displayed/shared text; wrong platform/VM labels propagate                                    | Optional diagnostics; no verification gate                                |
| `BundleResourceBrowserView` / nested row/browser views [A07](#a07)                 | `MachOParser.isMachOBinary`                                                                                                             | Magic recognition routes a file to MachOResourceViewer                                                                     | Optional resource browser                                                 |
| `AppInfoView` and nested bundle views [A08](#a08)                                  | `MachOParser.isMachOBinary`                                                                                                             | Existing executable routing to inspection UI                                                                               | Optional diagnostics                                                      |
| CertificateStore/Keychain/import/export/cache operations and views [A10–A16](#a10) | SS KeyStore/ALTCertificate and ALTX509Certificate                                                                                       | Identity storage/export/embedding uses CS P12/model indirectly; password name does not add encryption                      | Acquisition/storage required, advanced export UI optional                 |
| CodeSignValidator / VerifyCertificateOperation / OCSPValidator [A17–A19](#a17)     | CS certificate model via SS alias                                                                                                       | Product status checks (expiry/profile/team/serial/portal/OCSP paths), not CS SignatureVerifier                             | Retain explicit product policy while adding key/profile/signature proof   |

CodeSignValidator checks running profile/cert expiry, team/account mismatch, portal
serial presence when portal results are supplied, and whether the selected signer
serial occurs in profile certificates. It does not prove that a selected private key
matches that cert or independently authenticate all generated code/resource/entitlement
bytes. This is why “CS does not validate trust” is scoped to the package, not a claim
that SideStore has no certificate state checks. [A17–A19](#a17)

The five explicit app/Shared CodeSignKit import files are A04–A08. The official Xcode
project also declares CodeSignKit and links the product in SideBackup/widget phases;
the main app reaches it through SideSign and uses parser symbols. A package/product
link edge is distinct from an invocation of every API. No direct app-tree invocation
of CS CodeSigner, MachOSigner, CMSSigner, SignatureVerifier or TimestampAuthorityClient
was found after following ALTSigner and certificate aliases. [A01](#a01), [A09](#a09), [S08](#s08)

### 16.2 Certificate model consumer coverage

A tracked-Swift symbol search additionally covered `ALTX509Certificate` in ST's
Keychain; DeveloperPortalProxy; CertificateProvisioningFlow; CodeSignValidationFlow;
CodeSignValidator; OCSPValidator; VerifyCertificateOperation; StandaloneExecutionHandler;
ProfileManager; SignInFlowHandler; AppInfo/MachO views; and advanced certificate/developer
service/auth views. Complete paths are indexed in §21. These usages pass/display/store
certificate metadata or call SideSign wrappers; they do not introduce another CS signing
engine. ALTCertificate/ALTSigner aliases and certificate import/export/caching paths were
also followed using the existing [SideSign consumer audit](SIDESIGN.md#22-exactly-how-official-sidestore-uses-sidesign).

No material correction to SIDESTORE's signing/profile-refresh integration was established,
so that document was left byte-for-byte unchanged by this follow-up. Its earlier
future-CodeSignKit-audit wording describes the earlier investigation; this document and
REF now record the completed static audit.

## 17. Exact dependencies, native boundaries and licensing

### 17.1 Resolved graph

| Dependency / revision                                              | Runtime or tests                               | Used APIs and security responsibility                                                                     | Platform/native/license boundary                                                                                                                      |
|--------------------------------------------------------------------|------------------------------------------------|-----------------------------------------------------------------------------------------------------------|-------------------------------------------------------------------------------------------------------------------------------------------------------|
| swift-crypto **4.3.1**, `bb4ba815dab96d4edc1e0b86d7b9acf9ff973a84` | CS library and tests                           | Crypto SHA256, Insecure.SHA1, HMAC, SymmetricKey; CryptoExtras RSA and AES._CBC                           | Apache-2.0 project; bundled native notices separate; Crypto on normal Darwin re-exports CryptoKit                                                     |
| swift-asn1 **1.6.0**, `9f542610331815e29cc3821d3b6f488db8715517`   | CS direct library/test; also crypto transitive | ASN1ObjectIdentifier(elements:) and DER.Serializer for CS OIDs; CryptoExtras uses broader DER/key parsing | Apache-2.0; Swift source; manifest tools6.0; not the decoder for CS's manual CMS/P12/X509                                                             |
| CCryptoBoringSSL / shims / CryptoBoringWrapper                     | swift-crypto internal runtime targets          | RSA import/generation/sign/verify; AES block permutation used by CBC                                      | Vendored C/C++/assembly boundary; crypto manifest records BoringSSL `0226f30467f540a3f62ef48d453f93927da199b6`; not an independently resolved package |
| CryptoKit                                                          | Normal Darwin Crypto digest/HMAC forwarding    | System cryptographic primitives exposed through Crypto                                                    | Apple platform framework; deployment/build backend selection must be checked for final build                                                          |
| OpenSSL XCFramework wrapper artifact **3.6.2000**                  | Darwin **CS test target only**                 | Declared test dependency; no source `import OpenSSL` found                                                | Binary provenance/build contents/license not established from declaration                                                                             |
| Foundation / Dispatch / FoundationNetworking                       | Runtime platform modules                       | Data/plists/files/regex/parallel resource work/optional TSA HTTP                                          | OS/runtime implementation; not a package pin                                                                                                          |
| Security                                                           | **No direct CS library import found**          | No SecTrust/SecIdentity/keychain validation supplied by CS                                                | Do not infer Security trust checks from running on iOS                                                                                                |

CS exact package declarations and its Package.resolved contain only swift-crypto and
swift-asn1. Crypto's ASN1 range resolves to the same checkout; no other external runtime
Swift package was found in this graph. Crypto's internal CXKCP targets belong to its
broader platform-selected product graph, not another CS algorithm claimed audited here.
No resolver was run. [C00](#c00), [D01–D06](#d01)

The Darwin test binary declaration is:

- URL: `https://github.com/krzyzanowskim/OpenSSL/releases/download/3.6.2000/OpenSSL.xcframework.zip#CodeSignKit`
- SHA256: `37846a8bd302cb2443eff47f1045ab844d0cd40bf82cc6159cfad9aa5c3eff9e`

The checksum is manifest evidence, not a verified local archive hash. Runtime RSA/AES
still reaches BoringSSL through CryptoExtras; excluding the separately declared OpenSSL
test binary does not make runtime cryptography entirely Swift. The **openssl CLI** used
to generate test fixture P12s is yet another boundary: whichever executable TestFixtures
finds on the host. It is not pinned by the binaryTarget version. [C00](#c00), [T08](#t08), [D01–D03](#d01)

```mermaid
flowchart LR
    CS["CodeSignKit library"] --> Crypto["Crypto"]
    CS --> Extra["CryptoExtras"]
    CS --> ASN["SwiftASN1"]
    Extra --> Crypto
    Extra --> ASN
    Extra --> Native["CCryptoBoringSSL, shims and wrapper"]
    Crypto --> Darwin["CryptoKit on normal Darwin configuration"]
    Crypto --> Other["Selected native backends on other platforms"]
    Test["CodeSignKitTests"] -.-> SSL["Darwin OpenSSL binary target"]
    Fixtures["TestFixtures subprocesses"] -.-> Tools["Host clang, openssl and codesign"]
```

### 17.2 What needs a separate dependency audit

Boundary inspection confirmed RSA.swift's BoringSSL backing aliases, safe import size
guards, RSA_boring implementation, AES_CBC calls to AES block functions and their native
BoringSSL operations, digest forwarding and the ASN.1 OID serializer. It did not audit
all those packages or native algorithms. Separate investigations should cover:

- RSA key import/PKCS#1 and PKCS#8/SPKI parsing, padding/hash agreement, RNG/key generation,
  error semantics and native key lifetime across supported platforms.
- AES._CBC padding/error behavior, block primitive bridging and malformed ciphertext.
- CryptoKit versus BoringSSL digest/HMAC backends, constant-time/secret lifetime claims,
  native CVE/update policy and complete vendored license notices.
- SwiftASN1 strict DER bounds/canonical rules and its use inside CryptoExtras key parsing;
  CodeSignKit's manual ASN.1 must be reviewed independently rather than assuming it inherits them.
- Provenance/checksum/reproducible builds for any redistributed native binary artifacts.

### 17.3 Source provenance and license evidence

Pinned origin is `https://github.com/mahee96/CodeSignKit.git`. Source headers identify
Magesh K/CodeSignKit with 2026 dates; README credits/copyright names Magesh K and calls
the project independent of Apple. Root LICENSE contains the AGPL-3.0 text; README
states AGPLv3 and adds broad claims concerning combined works, network services,
proprietary/commercial use and App Store distribution. Record these statements as
project declarations, not a legal conclusion that each is an additional enforceable
term or that the base license forbids every commercial use. Only/or-later grant wording
and application of README conditions remain unresolved. [C22](#c22)

Swift-crypto and swift-asn1 have Apache-2.0 root license text and project source headers;
crypto's NOTICE points to additional component notices. A complete redistribution
inventory for BoringSSL/assembly/test vectors and optional artifacts is still required.
The package/README origin does not prove every handwritten cipher table/algorithm's
source provenance; no external derivation attribution was found in LegacyCiphers beyond
the project header. Do not remove existing headers or treat an adapter as a license
isolation mechanism. This task changes no notices/licenses and makes no legal
compatibility determination for a future byStore distribution. [C12](#c12), [C22](#c22), [D06](#d06)

## 18. Recommended byStore signing boundary

These are **Inferred recommendations**, not implemented functionality or an endorsement
that the pinned engine is ready for production. Keep account/portal, identity policy,
local signing, archive transport and profile-only refresh as distinct services.

### 18.1 Essential for initial installation/full resign

1. Accept immutable extracted input plus a typed target plan: canonical bundle/executable
   URLs, bundle IDs, roles, exact profile per executable bundle and explicit entitlement
   dictionaries. Reject unsupported layouts, encrypted executables and escaping links.
2. Validate signing identity before mutation: strict certificate import, key possession
   and public-key correspondence; approved chain/usage/validity policy; authenticated
   profile issuer and device/team/app/certificate/capability compatibility. Never select
   the first unrelated profile as recovery.
3. Use a private, unique staging tree with no outside-root writable targets. Build a
   single postorder target graph, seal only stable child output, fail on any read/parse
   error and define symlink support explicitly.
4. Hide CodeSignKit behind one SigningEngine adapter. Validate all format preconditions
   and address known generation/parser defects or select a different implementation.
   Keep raw builders and unvalidated P12/password APIs away from product flows.
5. Verify all slices, special slots, XML/DER semantic equivalence, signed resources,
   nested outputs, CMS and profile/identity policy with an independent validation path.
   Return a structured report identifying exactly which checks passed.
6. Publish a completed validated artifact atomically. Until publication, errors/cancellation
   discard only that job's staging output. Return artifact URL/hash, target reports,
   warnings, phase/cause and cleanup ownership; packaging/install remain separate.

### 18.2 Essential for normal refresh where profile-only is sufficient

Renew and authenticate profiles, validate device/team/certificate/identifier/capabilities
against the existing installation, then use the device backend's profile-install path.
Track partial profile-install outcomes and persisted expiration state. A failed proof
or changed signing identity may require an explicit full-resign branch; it must not
silently run the complete signer for every refresh. CodeDirectory/CMS/resource generation
is excluded from the normal pinned SideStore refresh path. [A02](#a02), [A03](#a03)

### 18.3 Recommended security/operational improvements

| Contract              | Proposed requirement                                                                                   | Finding addressed                     |
|-----------------------|--------------------------------------------------------------------------------------------------------|---------------------------------------|
| Identity session      | Validated key/cert/chain held once per job, narrow lifetime; secure persistence separate               | F01/F02/F16/F19 and repeated P12 work |
| Explicit entitlements | Typed map for each executable role; reject unsupported values/capabilities; prove XML/DER equality     | F07 and SS routing/profile fallback   |
| Input policy          | Size/count/depth/CPU/format/KDF budgets; checked integer arithmetic; strict DER                        | F04/F05/F06/F12                       |
| Structured errors     | Phase, target, underlying error, deterministic retry/discard policy                                    | F10/F13                               |
| Progress              | Precomputed unique targets, byte/work metrics and completed verification phases                        | Duplicate/skipped callbacks           |
| Cancellation          | Cooperative checks before bounded work and between targets; no publication until verified              | F13; UI responsiveness                |
| Resource work         | Bounded concurrency or streaming where valid; fail on unreadable files; safe storage                   | F10/F11 and peak RSS                  |
| Recovery              | Disposable staging, publication journal/cleanup ownership, fault injection                             | F13/F15                               |
| Verification          | Independent parser/crypto implementation where practical; never trust only the producing engine        | F03/F18                               |
| Diagnostics           | No keys/P12/password/profile/device identifiers; metadata clearly labeled as untrusted until validated | F17/F19                               |

### 18.4 Optional and excluded capabilities

**Optional:** developer inspection UI, CSR acquisition when a valid identity is already
provided, secure user-requested identity export, narrowly tested non-iOS formats,
ad-hoc development tooling and secure timestamps if a real requirement appears.

**Exclude initially:** codesigntoolkit/SideSign CLI, interactive password/identity
file commands, arbitrary requirement language, generic standalone signature stripping,
macOS/XPC/kext/test-plugin/Watch nesting outside an explicit supported plan, broad
certificate diagnostics and timestamp networking. Excluding public APIs does not mean
removing their internal helpers if core signing still depends on them.

The minimal functional set is executable discovery/validation, thin ARM64 signing with
validated supported universal slices as needed, CodeDirectory and required special
slots, canonical XML/DER, correct requirements policy, RSA CMS for a validated identity,
resource sealing, supported nested-code postorder, structured writes/errors and
independent verification. Profile acquisition/validation and archive/install live outside
the engine. CryptoExtras/ASN1 and native notices remain part of any retained code path;
minimalism is not proof they can be removed from the build graph.

## 19. Existing tests, unresolved questions and proposed validation

### 19.1 What upstream tests actually cover

Eight files contain seven Swift Testing suites plus TestFixtures: 21 `@Test`
declarations, including one parameterized thin/FAT case. **Read only; none executed.**

| File                                  | Assertions present                                                                            | Coverage limit                                                                                     |
|---------------------------------------|-----------------------------------------------------------------------------------------------|----------------------------------------------------------------------------------------------------|
| CodeDirectoryBuilderTests [T01](#t01) | Header magic/version/offsets, page count/hash type/size                                       | Not independently verifies all page/special-slot bytes                                             |
| CodeResourcesBuilderTests [T02](#t02) | Small file map, Info.plist rules, executable/seal omissions                                   | No unreadable/race/symlink/added-file/large-tree cases                                             |
| RequirementsBuilderTests [T03](#t03)  | Legacy set magic/count/inner magic                                                            | Does not test active RequirementsCompiler type/match semantics                                     |
| DEREncoderTests [T04](#t04)           | Strings, bools, numbers, arrays/dicts/nesting/XML                                             | TRUE test expects noncanonical01; no external DER entitlement comparison                           |
| MachOSignerTests [T05](#t05)          | Synthetic thin sign/strip/resign, clang real thin/FAT, Apple codesign expectations            | Ordinary FAT fixtures do not establish FAT64; no malformed/identity/provisioning corpus            |
| SignatureVerifierTests [T06](#t06)    | Unsigned rejection, executable byte tamper, optional real compiled CMS case                   | No special-slot/resource-manifest replacement/trust/requirements negatives                         |
| AppBundleSigningTests [T07](#t07)     | Small app sign/verify/strip, real app, complex dylib/framework/appex/xctest/xpc/resource tree | Self-signed desktop fixtures are not iOS profile/device acceptance                                 |
| TestFixtures [T08](#t08)              | Temp paths; host clang compilation; host openssl self-signed RSA/P12; host codesign checks    | External tool versions not pinned; some tests gated on macOS clang; no credentials/device fixtures |

`verifyWithAppleCodeSign` returns `(true, "Skipped: ...")` if codesign is unavailable
or on non-macOS. Several tests are gated by clang availability rather than independently
requiring codesign. Test source expecting success is not an executed result, and a
future harness must report skipped external verification separately. The manifest's
OpenSSL binary dependency is not imported by these tests; fixtures invoke host openssl
as a process. Fixtures use UUID temp paths and remove many files but are not a production
secret-staging design; failing commands can leave files. [T05–T08](#t05), [C00](#c00)

### 19.2 Proposed tests and acceptance gates

The following are future work, not commands run or tests added in this task. Synthetic
fixtures should contain no user identities; device/auth steps require separate explicit
authorization.

| Priority / ID | Proposed case                                                                                                                              | Required observation                                                                       |
|---------------|--------------------------------------------------------------------------------------------------------------------------------------------|--------------------------------------------------------------------------------------------|
| P0 V01        | P12 export with nonempty password; independent ASN.1 inspection, wrong-password import, MacData mutation                                   | Encrypted key/integrity or explicit unsupported failure; no false secure-export claim      |
| P0 V02        | Mismatched cert/key, reversed chain, multiple keys/certs, duplicate serial issuers, malformed/expired/untrusted leaf                       | Deterministic identity selection and verified correspondence/policy                        |
| P0 V03        | PBKDF2 PRF omitted, PRF at index2/3, keyLength present/absent, unknown OIDs, zero/huge iterations, Unicode passwords                       | RFC vectors/interoperability; bounded work and strict rejection                            |
| P0 V04        | Replace Info.plist/XML/DER/requirements/CodeResources, mutate manifest+resource together, add unlisted file, unreadable/missing seal       | Independent special-slot binding and complete resource failure detection                   |
| P0 V05        | CMS wrong messageDigest/contentType, duplicate attrs, unrelated cert, bad RSA signature/algorithms, ad-hoc misflag                         | Explicit rejection under chosen identity policy                                            |
| P0 V06        | Truncated headers, zero/oversized cmds, overflowing ranges, overlapping slices, huge alignment, zero arch count, malformed SuperBlob/ASN.1 | Bounded typed errors; no trap, hang, unsafe outside-root write or allocation spike         |
| P0 V07        | Missing-signature load command with exact slack/no slack/nonzero following section; old signature before tail data                         | Preserve all meaningful bytes or reject; external structural comparison                    |
| P1 V08        | FAT32/FAT64, endian variants, thin32/64, all supported CPUs, inconsistent slice IDs/entitlements                                           | Independently validate every slice; explicit unsupported decisions                         |
| P1 V09        | Known DER booleans/negative integers/large numbers/unsupported values and plist-to-DER fixtures                                            | Canonical representation and XML/DER semantic equality                                     |
| P1 V10        | Active requirements compiler with/without team; external decoding and evaluation                                                           | Correct designated type/equality expression or explicit replacement policy                 |
| P0 V11        | Escaping executable plist paths, absolute/parent manifest keys, inside/outside symlinks, link swaps during reads                           | No source/root escape; faithful supported link policy                                      |
| P1 V12        | Main+multiple appex, nested framework/dylib, same basename, cross-category nesting, resource-only/versioned layouts                        | Correct unique graph/order, final child seals and exact per-target profiles/XML            |
| P1 V13        | Unreadable resources, invalid regex/ties, TSan concurrent hashing, repeated deterministic builds                                           | No silent empty hashes or races; deterministic policy                                      |
| P1 V14        | Disk full/write/permission failures after each target, cancellation/crash and concurrent jobs                                              | No published partial artifact; source untouched; cleanup owns only job files               |
| P1 V15        | Large application/FAT and many resources on physical-device memory budget                                                                  | Measured peak RSS/time/concurrency; bounded resource policy                                |
| P2 V16        | Valid/rejected/malformed RFC3161 responses, wrong imprint/nonce, untrusted token, timeout                                                  | Exclude helper until full envelope/binding/trust validation passes                         |
| P0 V17        | Independent desktop signature/DER/requirements checks followed by supported iOS install/launch/full-resign/self-update matrix              | Separate evidence for file correctness, provisioning acceptance and actual device behavior |
| P0 V18        | Normal profile-only refresh, partial extension profile update, changed cert/team requiring full resign                                     | No accidental signing on normal refresh; explicit recoverable state transitions            |
| P1 V19        | Source/license/native artifact reproducibility and notice inventory                                                                        | Recorded permitted distribution/provenance decision                                        |

### 19.3 Open decisions

- Which pinned defects are fixed in a maintained fork, which are replaced, and what
  independent verifier is available in-process versus development/CI acceptance?
- Which iOS versions, CPU slices, page sizes, executable segment flags and bundle shapes
  form byStore's first supported contract? No blanket support conclusion is justified.
- Which profile issuer/trust/certificate/device policy is required and which service
  owns it? Generic plist parsing and portal status are insufficient substitutes.
- Will identity transfer use P12 at all, and how will encryption, MAC, correspondence,
  chain retention and secret lifetime be enforced?
- Can target planning avoid repeated executable signing and support bounded memory/
  cancellation without exposing engine internals to product flows?
- Does Apple accept the pinned DER/requirements/resource output on any intended iOS
  version, and under which fixtures? Static inspection and upstream test source do not answer this.
- What license grant/README conditions and complete native notices apply to redistribution?

## 20. Validation record for this audit

- Inspected every tracked library Swift file, CLI, test/fixture file, package/lockfile,
  README/license; traced selected swift-crypto/swift-asn1 implementation boundaries.
- Searched tracked SS/ST Swift consumers, explicit imports/re-exports, aliases and
  constructor/method calls. Matrix references were checked against actual bodies.
- Checked 79 indexed source/configuration entries and 153 symbol tokens, plus 17 additional
  certificate-model consumer sites; all 34 tracked CodeSignKit files are indexed.
- Verified local source permalink paths/line bounds and indexed symbol tokens; checked
  document file/fragment links, evidence anchors, fences and Mermaid structure.
- Manually reviewed all four new diagram participants, control blocks and dependencies. Renderer
  validation was not run; no Mermaid dependency was installed.
- Confirmed the five audit pins, unchanged root HEAD/branch, clean reference worktrees
  and unchanged reference revision/status snapshot at completion. A broader scan also
  identified pre-existing broken alternate-object paths in legacy AltSideStore `.build`
  checkouts; those generated caches were not repaired or used as audit sources.
- Reviewed documentation diff/whitespace and modification scope. No application/reference
  source or unrelated project files changed; SIDESTORE retains its pre-task hash.
- No compilation, test suite, signing/verification execution, package resolution,
  credentials, Apple/device operations, commits or pushes. Planned cases above remain
  unexecuted. Source inspection is not cryptographic or operational certification.

## 21. Source reference index

All source links below use the audited commit, not a moving branch. The line points
to a defining or relevant symbol; related bodies are in the same indexed file.
The complete twenty-file library and eight test/fixture files are represented.

| Evidence            | Pinned path and line                                                                                                                                                                                                                                                 | Checked symbols                                                                                      |
|---------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------|
| <a id="c00"></a>C00 | CS: [Package.swift:3](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Package.swift#L3)                                                                                                                                         | `Package`, `OpenSSL`                                                                                 |
| C00                 | CS: [Package.resolved:1](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Package.resolved#L1)                                                                                                                                   | Manifest, lockfile or prose; no code symbol asserted                                                 |
| C00                 | CS: [.gitignore:1](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/.gitignore#L1)                                                                                                                                               | Ignore rules; generated build/dependency/IDE paths, no code symbol asserted                          |
| <a id="c01"></a>C01 | CS: [Sources/CodeSigner.swift:12](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/CodeSigner.swift#L12)                                                                                                                 | `CodeSigner`, `signItem`, `collectEmbeddedItems`, `resolveTarget`                                    |
| <a id="c02"></a>C02 | CS: [Sources/MachOSigner.swift:12](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/MachOSigner.swift#L12)                                                                                                               | `MachOSigner`, `signThinBinary`, `signFatBinary`, `removeSignature`                                  |
| <a id="c03"></a>C03 | CS: [Sources/MachOParser.swift:13](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/MachOParser.swift#L13)                                                                                                               | `MachOParser`, `getThinBinaryData`, `parseRawSignatureBlob`, `ASN1Decoder`                           |
| <a id="c04"></a>C04 | CS: [Sources/CodeDirectoryBuilder.swift:13](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/CodeDirectoryBuilder.swift#L13)                                                                                             | `CodeDirectoryBuilder`, `setSpecialSlotDigest`, `build`                                              |
| <a id="c05"></a>C05 | CS: [Sources/CodeResourcesBuilder.swift:13](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/CodeResourcesBuilder.swift#L13)                                                                                             | `CodeResourcesBuilder`, `build`, `evaluate`                                                          |
| <a id="c06"></a>C06 | CS: [Sources/CMSSigner.swift:14](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/CMSSigner.swift#L14)                                                                                                                   | `CMSSigner`, `sign`, `leafCertificate`, `AppleWWDRCertPEM`                                           |
| <a id="c07"></a>C07 | CS: [Sources/PKCS12Parser.swift:14](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/PKCS12Parser.swift#L14)                                                                                                             | `PKCS12Parser`, `processSafeBag`, `derivePBKDF2Key`, `derivePKCS12Key`                               |
| <a id="c08"></a>C08 | CS: [Sources/PKCS12Builder.swift:13](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/PKCS12Builder.swift#L13)                                                                                                           | `PKCS12Builder`, `build`                                                                             |
| <a id="c09"></a>C09 | CS: [Sources/CSRBuilder.swift:13](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/CSRBuilder.swift#L13)                                                                                                                 | `CSRSubject`, `CSRBuilder`, `generate`                                                               |
| <a id="c10"></a>C10 | CS: [Sources/ASN1Helper.swift:13](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/ASN1Helper.swift#L13)                                                                                                                 | `ASN1Helper`, `parseTLV`, `parseSequenceChildren`, `X509Certificate`                                 |
| <a id="c11"></a>C11 | CS: [Sources/DEREncoder.swift:11](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/DEREncoder.swift#L11)                                                                                                                 | `DEREncoder`, `encodeValue`, `encodePlistXML`                                                        |
| <a id="c12"></a>C12 | CS: [Sources/LegacyCiphers.swift:11](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/LegacyCiphers.swift#L11)                                                                                                           | `RC2Cipher`, `TripleDESCipher`, `decryptCBC`                                                         |
| <a id="c13"></a>C13 | CS: [Sources/RequirementsCompiler.swift:11](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/RequirementsCompiler.swift#L11)                                                                                             | `RequirementOpcode`, `RequirementsCompiler`, `compileDesignatedRequirement`, `wrapInRequirementsSet` |
| <a id="c14"></a>C14 | CS: [Sources/RequirementsBuilder.swift:12](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/RequirementsBuilder.swift#L12)                                                                                               | `RequirementsBuilder`, `buildDesignatedRequirement`, `buildEmpty`                                    |
| <a id="c15"></a>C15 | CS: [Sources/SuperBlobBuilder.swift:12](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/SuperBlobBuilder.swift#L12)                                                                                                     | `SuperBlobBuilder`, `addRequirementsBlob`, `build`                                                   |
| <a id="c16"></a>C16 | CS: [Sources/SignatureVerifier.swift:14](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/SignatureVerifier.swift#L14)                                                                                                   | `VerificationResult`, `SignatureVerifier`, `verifyCodeDirectoryPages`, `verifyCMSSignatureBlob`      |
| <a id="c17"></a>C17 | CS: [Sources/TimestampAuthorityClient.swift:32](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/TimestampAuthorityClient.swift#L32)                                                                                     | `TimestampAuthorityClient`, `fetchTimestampToken`, `extractTimeStampToken`                           |
| <a id="c18"></a>C18 | CS: [Sources/Data+Binary.swift:56](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/Data%2BBinary.swift#L56)                                                                                                             | `readUInt32`, `readUInt64`, `writeUInt32BigEndian`                                                   |
| <a id="c19"></a>C19 | CS: [Sources/CodeSignerTypes.swift:12](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/CodeSignerTypes.swift#L12)                                                                                                       | `CodeSignerError`, `CodeSigningOptions`, `CodeSigningConstants`                                      |
| <a id="c20"></a>C20 | CS: [Sources/Constants.swift:11](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Sources/Constants.swift#L11)                                                                                                                   | `Constants`, `bundleExtensions`, `defaultCodeResourcesRules2`                                        |
| <a id="c21"></a>C21 | CS: [CLI/main.swift:14](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/CLI/main.swift#L14)                                                                                                                                     | `printUsage`                                                                                         |
| <a id="c22"></a>C22 | CS: [README.md:1](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/README.md#L1)                                                                                                                                                 | Manifest, lockfile or prose; no code symbol asserted                                                 |
| C22                 | CS: [LICENSE:1](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/LICENSE#L1)                                                                                                                                                     | Manifest, lockfile or prose; no code symbol asserted                                                 |
| <a id="t01"></a>T01 | CS: [Tests/CodeDirectoryBuilderTests.swift:15](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Tests/CodeDirectoryBuilderTests.swift#L15)                                                                                       | `CodeDirectoryBuilderTests`                                                                          |
| <a id="t02"></a>T02 | CS: [Tests/CodeResourcesBuilderTests.swift:14](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Tests/CodeResourcesBuilderTests.swift#L14)                                                                                       | `CodeResourcesBuilderTests`                                                                          |
| <a id="t03"></a>T03 | CS: [Tests/RequirementsBuilderTests.swift:14](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Tests/RequirementsBuilderTests.swift#L14)                                                                                         | `RequirementsBuilderTests`                                                                           |
| <a id="t04"></a>T04 | CS: [Tests/DEREncoderTests.swift:14](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Tests/DEREncoderTests.swift#L14)                                                                                                           | `DEREncoderTests`                                                                                    |
| <a id="t05"></a>T05 | CS: [Tests/MachOSignerTests.swift:14](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Tests/MachOSignerTests.swift#L14)                                                                                                         | `MachOSignerTests`                                                                                   |
| <a id="t06"></a>T06 | CS: [Tests/SignatureVerifierTests.swift:14](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Tests/SignatureVerifierTests.swift#L14)                                                                                             | `SignatureVerifierTests`                                                                             |
| <a id="t07"></a>T07 | CS: [Tests/AppBundleSigningTests.swift:14](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Tests/AppBundleSigningTests.swift#L14)                                                                                               | `AppBundleSigningTests`                                                                              |
| <a id="t08"></a>T08 | CS: [Tests/TestFixtures.swift:11](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Tests/TestFixtures.swift#L11)                                                                                                                 | `TestFixtures`                                                                                       |
| <a id="s01"></a>S01 | SS: [Sources/CodeSigning/CodeSignerAPI.swift:25](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/CodeSigning/CodeSignerAPI.swift#L25)                                                                                    | `AppBundleSigner`, `signApp`                                                                         |
| <a id="s02"></a>S02 | SS: [Sources/Certificates/PKCS12Parser.swift:13](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Certificates/PKCS12Parser.swift#L13)                                                                                    | `extract`, `create`                                                                                  |
| <a id="s03"></a>S03 | SS: [Sources/Models/KeyStore.swift:13](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/KeyStore.swift#L13)                                                                                                        | `KeyStore`, `exportP12`                                                                              |
| <a id="s04"></a>S04 | SS: [Sources/Models/CertificateRequest.swift:12](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/CertificateRequest.swift#L12)                                                                                    | `CertificateRequest`, `CSRBuilder`                                                                   |
| <a id="s05"></a>S05 | SS: [Sources/Certificates/CertificateParser.swift:12](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Certificates/CertificateParser.swift#L12)                                                                          | `CertificateParser`, `extractDER`                                                                    |
| <a id="s06"></a>S06 | SS: [Sources/Models/X509Certificate.swift:10](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/X509Certificate.swift#L10)                                                                                          | `X509Certificate`, `MetadataKey`                                                                     |
| <a id="s07"></a>S07 | SS: [Sources/Models/AppBundle.swift:12](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/AppBundle.swift#L12)                                                                                                      | `AppBundle`, `loadEntitlementsString`, `dumpMachOInfo`                                               |
| <a id="s08"></a>S08 | SS: [Sources/Compatibility.swift:36](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Compatibility.swift#L36)                                                                                                            | `ALTSigner`, `ALTCertificate`, `ALTX509Certificate`, `isPKCS12`                                      |
| <a id="s09"></a>S09 | SS: [Sources/DeveloperPortal/Certificates.swift:14](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/DeveloperPortal/Certificates.swift#L14)                                                                              | `fetchCertificates`, `addCertificate`, `revokeCertificate`                                           |
| <a id="s10"></a>S10 | SS: [Sources/DeveloperPortal/DeveloperPortalAPI.swift:241](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/DeveloperPortal/DeveloperPortalAPI.swift#L241)                                                                | `DeveloperPortalAPI`, `X509Certificate`                                                              |
| <a id="s11"></a>S11 | SS: [Sources/Models/DeveloperPortalResponses.swift:88](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/DeveloperPortalResponses.swift#L88)                                                                        | `X509Certificate`                                                                                    |
| <a id="s12"></a>S12 | SS: [Sources/Models/ProvisioningProfile.swift:12](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/ProvisioningProfile.swift#L12)                                                                                  | `ProvisioningProfile`, `X509Certificate`                                                             |
| <a id="s13"></a>S13 | SS: [Sources/Models/InfoPlistParser.swift:12](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/InfoPlistParser.swift#L12)                                                                                          | `InfoPlistParser`                                                                                    |
| <a id="s14"></a>S14 | SS: [CLI/CommandHandler.swift:75](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/CLI/CommandHandler.swift#L75)                                                                                                                  | `handleSign`, `handleVerify`, `handleDisplay`, `handleRemoveSignature`, `handleP12`, `handleCSR`     |
| <a id="s15"></a>S15 | SS: [Package.swift:1](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Package.swift#L1)                                                                                                                                          | `CodeSignKit`                                                                                        |
| <a id="a01"></a>A01 | ST: [SideStore/Core/Operations/PipelineOperations/ResignAppOperation.swift:13](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/ResignAppOperation.swift#L13)                       | `ResignAppOperation`, `signApp`                                                                      |
| <a id="a02"></a>A02 | ST: [SideStore/Core/Operations/OperationStepDefinition.swift:38](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/OperationStepDefinition.swift#L38)                                                   | `PipelineStepDefinition`                                                                             |
| <a id="a03"></a>A03 | ST: [SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift:13](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift#L13)                     | `RefreshAppOperation`, `installProvisioningProfiles`                                                 |
| <a id="a04"></a>A04 | ST: [SideStore/Core/Certificates/CertificateManager.swift:313](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Certificates/CertificateManager.swift#L313)                                                       | `readBinaryCertificate`, `MachOParser`                                                               |
| <a id="a05"></a>A05 | ST: [Shared/Extensions/Bundle+AltStore.swift:12](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/Shared/Extensions/Bundle%2BAltStore.swift#L12)                                                                                 | `appGroups`, `MachOParser`                                                                           |
| <a id="a06"></a>A06 | ST: [SideStore/Views/Components/MachOResourceViewer.swift:13](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Components/MachOResourceViewer.swift#L13)                                                         | `MachOResourceViewer`, `loadMachO`, `generateDumpText`                                               |
| <a id="a07"></a>A07 | ST: [SideStore/Views/Components/BundleResourceBrowserView.swift:1](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Components/BundleResourceBrowserView.swift#L1)                                               | `MachOParser`                                                                                        |
| <a id="a08"></a>A08 | ST: [SideStore/Views/Components/AppInfoView.swift:1](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Components/AppInfoView.swift#L1)                                                                           | `MachOParser`                                                                                        |
| <a id="a09"></a>A09 | ST: [AltStore.xcodeproj/project.pbxproj:1](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore.xcodeproj/project.pbxproj#L1)                                                                                               | `CodeSignKit`                                                                                        |
| <a id="a10"></a>A10 | ST: [SideStore/Core/Certificates/CertificateStore.swift:12](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Certificates/CertificateStore.swift#L12)                                                             | `CertificateStore`, `export`                                                                         |
| <a id="a11"></a>A11 | ST: [AltStore/Core/Components/Keychain.swift:119](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Components/Keychain.swift#L119)                                                                                 | `ALTX509Certificate`                                                                                 |
| <a id="a12"></a>A12 | ST: [SideStore/Core/Operations/PipelineOperations/CacheSigningCertOperation.swift:12](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/CacheSigningCertOperation.swift#L12)         | `CacheSigningCertOperation`                                                                          |
| <a id="a13"></a>A13 | ST: [SideStore/Core/Operations/PipelineOperations/UpdateAppCertificateOperation.swift:14](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/UpdateAppCertificateOperation.swift#L14) | `UpdateAppCertificateOperation`                                                                      |
| <a id="a14"></a>A14 | ST: [SideStore/Views/Settings/Advanced/Certificates/CertificateExporter.swift:12](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Certificates/CertificateExporter.swift#L12)                 | `CertificateExporter`, `shareP12`                                                                    |
| <a id="a15"></a>A15 | ST: [SideStore/Views/Settings/Advanced/Certificates/CertificatesViewModel.swift:31](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Certificates/CertificatesViewModel.swift#L31)             | `CertificatesViewModel`, `ALTX509Certificate`                                                        |
| <a id="a16"></a>A16 | ST: [AltStore/Core/Model/DatabaseManager/DatabaseManager.swift:1](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Model/DatabaseManager/DatabaseManager.swift#L1)                                                 | `saveX509Certificate`                                                                                |
| <a id="a17"></a>A17 | ST: [SideStore/Core/Certificates/CodeSignValidator.swift:41](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Certificates/CodeSignValidator.swift#L41)                                                           | `CodeSignValidator`, `validate`                                                                      |
| <a id="a18"></a>A18 | ST: [SideStore/Core/Operations/PipelineOperations/VerifyCertificateOperation.swift:14](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/VerifyCertificateOperation.swift#L14)       | `VerifyCertificateOperation`                                                                         |
| <a id="a19"></a>A19 | ST: [SideStore/Core/Certificates/OCSPValidator.swift:43](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Certificates/OCSPValidator.swift#L43)                                                                   | `OCSPValidator`                                                                                      |
| <a id="d01"></a>D01 | CR: [Package.swift:1](https://github.com/apple/swift-crypto/blob/bb4ba815dab96d4edc1e0b86d7b9acf9ff973a84/Package.swift#L1)                                                                                                                                          | `CCryptoBoringSSL`, `CryptoExtras`                                                                   |
| <a id="d02"></a>D02 | CR: [Sources/CryptoExtras/RSA/RSA.swift:26](https://github.com/apple/swift-crypto/blob/bb4ba815dab96d4edc1e0b86d7b9acf9ff973a84/Sources/CryptoExtras/RSA/RSA.swift#L26)                                                                                              | `BackingPrivateKey`, `derRepresentation`                                                             |
| D02                 | CR: [Sources/CryptoExtras/RSA/RSA_boring.swift:90](https://github.com/apple/swift-crypto/blob/bb4ba815dab96d4edc1e0b86d7b9acf9ff973a84/Sources/CryptoExtras/RSA/RSA_boring.swift#L90)                                                                                | `BoringSSLRSAPrivateKey`                                                                             |
| <a id="d03"></a>D03 | CR: [Sources/CryptoExtras/AES/AES_CBC.swift:27](https://github.com/apple/swift-crypto/blob/bb4ba815dab96d4edc1e0b86d7b9acf9ff973a84/Sources/CryptoExtras/AES/AES_CBC.swift#L27)                                                                                      | `_CBC`, `decrypt`                                                                                    |
| D03                 | CR: [Sources/CryptoExtras/AES/Block Function.swift:1](https://github.com/apple/swift-crypto/blob/bb4ba815dab96d4edc1e0b86d7b9acf9ff973a84/Sources/CryptoExtras/AES/Block%20Function.swift#L1)                                                                        | `CCryptoBoringSSL_AES_decrypt`                                                                       |
| <a id="d04"></a>D04 | CR: [Sources/Crypto/Digests/Digests.swift:15](https://github.com/apple/swift-crypto/blob/bb4ba815dab96d4edc1e0b86d7b9acf9ff973a84/Sources/Crypto/Digests/Digests.swift#L15)                                                                                          | `CryptoKit`                                                                                          |
| <a id="d05"></a>D05 | ASN: [Package.swift:1](https://github.com/apple/swift-asn1/blob/9f542610331815e29cc3821d3b6f488db8715517/Package.swift#L1)                                                                                                                                           | `SwiftASN1`                                                                                          |
| D05                 | ASN: [Sources/SwiftASN1/Basic ASN1 Types/ObjectIdentifier.swift:24](https://github.com/apple/swift-asn1/blob/9f542610331815e29cc3821d3b6f488db8715517/Sources/SwiftASN1/Basic%20ASN1%20Types/ObjectIdentifier.swift#L24)                                             | `ASN1ObjectIdentifier`                                                                               |
| <a id="d06"></a>D06 | CR: [LICENSE.txt:1](https://github.com/apple/swift-crypto/blob/bb4ba815dab96d4edc1e0b86d7b9acf9ff973a84/LICENSE.txt#L1)                                                                                                                                              | Manifest, lockfile or prose; no code symbol asserted                                                 |
| D06                 | CR: [NOTICE.txt:1](https://github.com/apple/swift-crypto/blob/bb4ba815dab96d4edc1e0b86d7b9acf9ff973a84/NOTICE.txt#L1)                                                                                                                                                | Manifest, lockfile or prose; no code symbol asserted                                                 |
| D06                 | ASN: [LICENSE.txt:1](https://github.com/apple/swift-asn1/blob/9f542610331815e29cc3821d3b6f488db8715517/LICENSE.txt#L1)                                                                                                                                               | Manifest, lockfile or prose; no code symbol asserted                                                 |

### Additional SideStore certificate-model sites

These complete the tracked-Swift ALTX509Certificate inventory beyond the traced files
above; they are metadata/type consumers, not extra CS signing calls.

| Pinned path and first model-use line                                                                                                                                                                                                                                                                 | Usage                                     |
|------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|-------------------------------------------|
| [SideStore/Core/Auth/DeveloperPortalProxy.swift:43](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Auth/DeveloperPortalProxy.swift#L43)                                                                                                         | `ALTX509Certificate` model/alias consumer |
| [SideStore/Core/Auth/Flows/CertificateProvisioningFlow.swift:14](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Auth/Flows/CertificateProvisioningFlow.swift#L14)                                                                               | `ALTX509Certificate` model/alias consumer |
| [SideStore/Core/Auth/Flows/CodeSignValidationFlow.swift:28](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Auth/Flows/CodeSignValidationFlow.swift#L28)                                                                                         | `ALTX509Certificate` model/alias consumer |
| [SideStore/Core/Operations/StandaloneExecutionHandler.swift:24](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneExecutionHandler.swift#L24)                                                                                 | `ALTX509Certificate` model/alias consumer |
| [SideStore/Core/Profiles/ProfileManager.swift:184](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Profiles/ProfileManager.swift#L184)                                                                                                           | `ALTX509Certificate` model/alias consumer |
| [SideStore/Handlers/SignInFlowHandler.swift:448](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Handlers/SignInFlowHandler.swift#L448)                                                                                                               | `ALTX509Certificate` model/alias consumer |
| [SideStore/Views/Settings/Advanced/Certificates/CertificateDetailView.swift:35](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Certificates/CertificateDetailView.swift#L35)                                                 | `ALTX509Certificate` model/alias consumer |
| [SideStore/Views/Settings/Advanced/Certificates/CertificateRowView.swift:13](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Certificates/CertificateRowView.swift#L13)                                                       | `ALTX509Certificate` model/alias consumer |
| [SideStore/Views/Settings/Advanced/Certificates/CertificateTypes.swift:37](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Certificates/CertificateTypes.swift#L37)                                                           | `ALTX509Certificate` model/alias consumer |
| [SideStore/Views/Settings/Advanced/Certificates/CertificatesListView.swift:15](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Certificates/CertificatesListView.swift#L15)                                                   | `ALTX509Certificate` model/alias consumer |
| [SideStore/Views/Settings/Advanced/Certificates/CertificatesView.swift:42](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Certificates/CertificatesView.swift#L42)                                                           | `ALTX509Certificate` model/alias consumer |
| [SideStore/Views/Settings/Advanced/Certificates/PrivateKeyTextInputView.swift:15](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Certificates/PrivateKeyTextInputView.swift#L15)                                             | `ALTX509Certificate` model/alias consumer |
| [SideStore/Views/Settings/Advanced/Certificates/SetCertificateAlertViewController.swift:15](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Certificates/SetCertificateAlertViewController.swift#L15)                         | `ALTX509Certificate` model/alias consumer |
| [SideStore/Views/Settings/Advanced/DeveloperServices/Certificates/CertificatePortalDetailView.swift:13](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/DeveloperServices/Certificates/CertificatePortalDetailView.swift#L13) | `ALTX509Certificate` model/alias consumer |
| [SideStore/Views/Settings/Advanced/DeveloperServices/Certificates/CertificatesPortalListView.swift:17](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/DeveloperServices/Certificates/CertificatesPortalListView.swift#L17)   | `ALTX509Certificate` model/alias consumer |
| [SideStore/Views/Settings/Advanced/DeveloperServices/DeveloperServicesViewModel.swift:18](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/DeveloperServices/DeveloperServicesViewModel.swift#L18)                             | `ALTX509Certificate` model/alias consumer |
| [SideStore/Views/Settings/Auth/RevokeCertificatesAlertViewController.swift:14](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Auth/RevokeCertificatesAlertViewController.swift#L14)                                                   | `ALTX509Certificate` model/alias consumer |

## 22. Primary format references used for comparison

These supplemental references were consulted on 2026-11-05. Apple links below are
moving upstream source comparisons, distinct from the pinned audited project sources
in §21. No external implementation or license text was copied into the project.

| Reference                                                                                                                                                   | Narrow claim supported                                                                                      |
|-------------------------------------------------------------------------------------------------------------------------------------------------------------|-------------------------------------------------------------------------------------------------------------|
| [RFC5652 §§5.3–5.6](https://www.rfc-editor.org/rfc/rfc5652.html)                                                                                            | CMS signed-attribute SET input, digest/content-type checks; structure alone does not establish trust policy |
| [RFC8018 Appendix A.2](https://www.rfc-editor.org/rfc/rfc8018.html#appendix-A.2)                                                                            | PBKDF2 optional keyLength and default HMAC-SHA1 PRF                                                         |
| [RFC3161 §§2.4.1–2.4.2](https://www.rfc-editor.org/rfc/rfc3161.html)                                                                                        | Timestamp request/response messageImprint and nonce association and token validation                        |
| [ITU-T X.690 §11.1](https://www.itu.int/ITU-T/studygroups/com07/X.690-199712-S.pdf)                                                                         | DER Boolean TRUE requires FF content octet                                                                  |
| [Apple Security CSCommon.h, SecRequirementType](https://github.com/apple-oss-distributions/Security/blob/main/OSX/libsecurity_codesigning/lib/CSCommon.h)   | Host requirement type1 versus designated type3                                                              |
| [Apple Security requirement.h, MatchOperation](https://github.com/apple-oss-distributions/Security/blob/main/OSX/libsecurity_codesigning/lib/requirement.h) | Exists operation0 has no value; equal operation1                                                            |
| [Apple XNU loader.h platform enums](https://github.com/apple-oss-distributions/xnu/blob/main/EXTERNAL_HEADERS/mach-o/loader.h)                              | Mac Catalyst6 and simulator platform7–9 assignments                                                         |
