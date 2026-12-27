# byStore licensing and third-party notices

The byStore-owned code that the project owner has authority to license is licensed under
**AGPL-3.0-only** ([license text](LICENSE)). This covers the original application,
backup helper, widget, shared packages, test fixtures and build or support code.
It does not replace any
third-party license, attribution, separately granted rights or trademark terms.

## Third-party source carried in this repository

| Component and scope | Provenance and license | Modification and notice requirements |
| --- | --- | --- |
| **IDevice** source and local build recipes | The source is based on [SideStore/idevice at `3e55c8486b2057e40c1f74aaaa1155c82341cf76`](https://github.com/SideStore/idevice/tree/3e55c8486b2057e40c1f74aaaa1155c82341cf76). The staged [MIT license](Dependencies/IDevice/LICENSE.txt) retains the 2026 Jackson Coxson copyright. The Rust dependency graph and any vendored or generated inputs keep their own terms. | byStore staged the source and build recipe on 2026-11-10 (BST-DEV-0002) and changed peer trust and service completion on 2026-11-12 (BST-DEV-0032). Preserve the MIT notice and all applicable file notices. The [patch manifest](Dependencies/IDevice/Build/SourcePatchManifest.json) records the pin, patch SHA-256, affected paths, build inputs and local-only artifact scope. The manifest and current device and simulator archives do not establish redistribution rights for the resolved native closure. |
| **RemotePairingKit** staged C++ candidate | [mahee96/RemotePairingKit at `e3f70d16c0c551540a533a39d540e78e5b0a60a8`](https://github.com/mahee96/RemotePairingKit/tree/e3f70d16c0c551540a533a39d540e78e5b0a60a8). The staged [GNU AGPL v3 text](Dependencies/RemotePairingKit/LICENSE), [license declaration](Dependencies/RemotePairingKit/README.md) and Magesh K.'s 2026 file notices are preserved. The different OpenSSL inputs used by the upstream manifest and the host harness are separately licensed. | **Modified by byStore on 2026-11-10 and 2026-11-11.** BST-DEV-0029 changed peer proof and handshake completion (`04d479a`), BST-DEV-0030 bounded packet/service processing (`ebf2a7d`), and BST-DEV-0031 changed TLS, the C ABI and reader lifetime (`c8b173d`). Comparing the staged tracked files to the pin shows 15 matching and 17 modified, with the same paths. Include this modification notice and the upstream license and file notices in any export of this source. Exact selected binary, OpenSSL linkage and source closure require separate review. |
| **OpenSSL 3.5.10 `libcrypto` XCFramework**, selected for M06 PKCS#12 | The [OpenSSL source release](https://github.com/openssl/openssl/tree/938b2b47eb2a7c2d12fd0f23aa14b560249883ca) is pinned to commit `938b2b47eb2a7c2d12fd0f23aa14b560249883ca`; source archive SHA-256 `809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03`; release signature SHA-256 `4e5d2a47208b18db1859b1c612bdb09b57a53c2941b643ace215081a0582798d`, verified against the OpenSSL release signing key. The carried [Apache-2.0 license](Packages/ByStoreInfrastructure/Vendor/OpenSSL/LICENSE.txt) is from that exact source archive. | byStore builds a static `libcrypto` XCFramework for iOS arm64, iOS Simulator arm64/x86_64 and macOS arm64/x86_64 using [`build_openssl_xcframework.sh`](scripts/build_openssl_xcframework.sh); the app does not link `libssl` or use OpenSSL TLS. The C shim is original byStore code. Preserve the license and any applicable attribution/patent notices, the exact source archive/signature/build inputs and the byStore modifications. This source integration does not pass DG distribution or release qualification; record final linked bytes and provide exact matching build/relink/source materials before any public artifact. |
| **SemanticVersion 0.4.0**, selected for M09 catalog release ordering | Pinned to [SwiftPackageIndex/SemanticVersion at `ea8eea9d89842a29af1b8e6c7677f1c86e72fa42`](https://github.com/SwiftPackageIndex/SemanticVersion/tree/ea8eea9d89842a29af1b8e6c7677f1c86e72fa42). The [Apache-2.0 license text](Dependencies/SemanticVersion/SemanticVersion-LICENSE.txt) and upstream source headers credit Dave Verwer, Sven A. Schmidt, and other contributors. | The Swift library source is carried unchanged. byStore adapted the local package manifest to omit the upstream test target. The app links the library through ByStoreWorkflows and includes its license in Support. Preserve the exact license, source notices and manifest modification notice. Distribution qualification remains separate. |

IDevice and RemotePairingKit are staged inputs for local verification and planned device
composition. The main app uses the selected OpenSSL artifact through the Infrastructure
package. The backup helper and widget carry their own target inputs and notices. Review
each source redistribution, including a repository export with vendored source, against
the selected product and channel.

## Project acknowledgements and separately delivered software

byStore credits [SideStore](https://github.com/SideStore/SideStore),
[AltStore](https://github.com/altstoreio/AltStore) and
[AltSideStore](https://github.com/buburod/AltSideStore) for reference behavior and
architecture. It also credits the maintainers of SideSign, Minimuxer and the
CodeSignKit, GSACryptoKit and AnisetteKit libraries, and the AltSign and PyDunk work
credited by SideSign. The exact audited revisions, file notices and unresolved
inherited spans are in the [source trace](docs/ARCHITECTURE.md#bst-val-0002-source-trace)
and [reference inventory](docs/REF.md). This acknowledgement does not license names,
artwork, binaries or unselected source.

[LocalDevVPN](https://github.com/jkcoxson/LocalDevVPN) and
[SideJITServer](https://github.com/nythepegasus/SideJITServer) are external companion or
service references. External IPA metadata, the reference helper, Apple SDK tools,
proprietary ADI libraries, unqualified Unicorn binaries and other projects' IPAs are
outside the byStore release grant. For an eventually included code, asset, tool,
library or support artifact, preserve its applicable notices and supply the exact
matching source, build and installation or relinking materials required by its
license. Follow the [approved release policy](docs/DECISIONS.md#bst-val-0050-release-policy)
and review the actual target and artifact before conveying it.
