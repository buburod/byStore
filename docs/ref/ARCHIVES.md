# Archive and Compression Architecture Audit

**Audit date:** 2026-11-06  
**Audit type:** Static source and integration audit; no builds or tests executed  
**Primary target:** byStore's pinned SideStore / AltSideStore archive stack

## 1. Executive Summary

The pinned ecosystem has two different ZIP implementations:

* SideSign implements ZIP32 parsing and writing in Swift. It calls the SideStore libdeflate C library for CRC-32 and raw
  DEFLATE only. libdeflate is not a ZIP archive manager. SideSign's archive façade is used for IPA inspection,
  extraction, staging, archive generation, backups and several other ZIP paths.
* ZIPFoundation is a separate ZIP container implementation used by Minimuxer for pre-iOS-17 Developer Disk Image
  download/extraction and for creating ZIPs of dumped provisioning profiles. It is not the normal IPA import, signing,
  packaging, install, or profile-refresh implementation.

The principal adoption blocker is the SideSign extraction façade: it constructs output URLs from archive entry names
without validating that the resolved path remains beneath the requested destination. That path is reached by IPA and
user-selected ZIP paths, as well as by the remote Anisette ODA library bundle. The OS sandbox still bounds the process;
source alone does not establish a host escape. It does establish that an archive entry can target a path outside the
extraction staging root if filesystem path resolution accepts the traversal.

SideSign's implementation is ZIP32-only, materializes each compressed and uncompressed file in memory, has no
application expansion quota, and does not reject incomplete central-directory parses. Its writer also narrows names,
sizes, entry counts, and offsets into ZIP32 fields without explicit bounds checks. IPA packaging relies on a best-effort
deinitializer to finalize the archive, so close/finalization errors can be suppressed.

ZIPFoundation has substantially broader container support: streaming file extraction/writing, ZIP64, stored and deflated
entries, data descriptors, CRC checks, path containment checks in FileManager.unzipItem, and a default policy that
rejects symlinks whose targets are lexically outside the symlink's parent. It still has no application-level byte,
entry-count, expansion-ratio, or time limits. Its containment check is lexical and does not pin filesystem traversal to
a root descriptor; callers must use a fresh private destination and still need an explicit policy for entry names,
collisions, symlinks, limits, cancellation and cleanup.

**Recommendation:** do not use SideSign's archive extraction façade on untrusted archives without replacing or hardening
that path. For byStore's own archive service, use one ZIPFoundation-backed implementation with a narrow application
policy layer. Treat all downloaded/imported IPA and ZIP data as untrusted; preflight names and metadata, bound work,
disallow or tightly constrain symlinks, extract into an isolated fresh directory using no-follow, root-relative
filesystem operations, validate the app bundle, sign the tree, rebuild and independently verify the resulting IPA. Keep
libdeflate only where SideSign or another dependency still requires it; do not add it as a second byStore ZIP stack.

This is a static source conclusion, not evidence of device acceptance, exploitability under every Foundation/filesystem
version, or production readiness. No test in this document was run.

## 2. Scope and Evidence Methodology

The audit read the requested existing references and then inspected the exact pinned manifests and source files named in
the reference index. Targeted searches covered archive API names, ZIPFoundation imports, archive creation/extraction
helpers, IPA operations, and the relevant Swift trees under SideStore, AltSideStore, SideSign and Minimuxer. It did not
inspect generated code, released binary contents, or unrelated transitive implementations.

Evidence labels used below:

* **Verified** — directly visible in a cited file at the stated pinned revision.
* **Inferred** — follows from verified code paths but depends on ordinary platform/API semantics or a caller sequence
  that was not executed.
* **Unverified** — requires a build, fixture, platform experiment, runtime observation, or external provenance evidence.
* **Not found** — absent after the stated targeted source search; not a claim about code outside that search scope.

For readability, narrative citations sometimes abbreviate a file to its component and filename; section 24 maps the
inspected source families to repository-relative paths and exact line ranges.

The pre-existing SideSign audit already identified ZIP32-only handling, lack of destination containment, whole-entry
buffers, CRC conditional on nonzero CRC, and ZIP writer finalization through deinit. This audit independently checked
those claims against Archive.swift and FileManagerZip.swift and expands the parser, consumer, ZIPFoundation, signing,
resource, and lifecycle analysis. The Minimuxer audit's DDI/profile-dump classification is confirmed. The CodeSignKit
audit's boundary that CodeSignKit signs bundle trees but does not itself unpack or repackage IPAs is consistent with the
source. No demonstrable factual contradiction in those audited sections was found.

No source, package manifest, lockfile, Xcode file, submodule, or dependency revision was changed. No network access,
build, dependency resolution, test, commit, push, or history-changing Git operation was performed. Git status and diff
inspection were used for repository-integrity checks.

## 3. Pinned Revisions and Repository Integrity

| Component     | Inspected checkout                   | Required revision                        | Result                                   |
|---------------|--------------------------------------|------------------------------------------|------------------------------------------|
| libdeflate    | ref/sources/libdeflate               | da6c7dae03b78dc71af973664575e4209786fbfe | **Verified exact match**                 |
| ZIPFoundation | ref/sources/ZIPFoundation            | 22787ffb59de99e5dc1fbfe80b19c97a904ad48d | **Verified exact match**, version 0.9.20 |
| SideSign      | ref/SideStore/Dependencies/SideSign  | 752d1ef602aa792a432ffa1e71646dc1ecf7363c | **Verified exact match**                 |
| Minimuxer     | ref/SideStore/Dependencies/minimuxer | 12be70dc2627307a16bfd2dc7a009080d5bec909 | **Verified exact match**                 |
| SideStore     | ref/SideStore                        | cd260851ae99bf1fc946b123db24e89c8cd21dc6 | **Verified exact match**                 |
| AltSideStore  | ref/AltSideStore                     | b71105e804ee3184ed840be27d7664a327cb989e | **Verified exact match**                 |

SideSign's Package.resolved pins libdeflate to the same commit; Minimuxer's Package.resolved pins ZIPFoundation 0.9.20
to the same commit. The inspected reference worktrees were clean. The root byStore worktree was clean before the audit.
Its branch and HEAD were not changed; this audit does not change any worktree state.

The local byStore application directory at /Users/bubu/Dev/other/byStore is outside the audit's archive source
inspection scope except for the documentation files authorized by the task. No project source or local project setup was
modified.

## 4. Archive Dependency Architecture

~~~mermaid
flowchart LR
    APP["SideStore / AltSideStore app"] --> SS["SideSign Swift archive façade"]
    SS --> ZIP32["Custom ZIP32 parser and writer"]
    ZIP32 --> LD["libdeflate C primitives: raw DEFLATE and CRC-32"]
    APP --> MM["Minimuxer"]
    MM --> ZF["ZIPFoundation"]
    ZF --> APPLE["Apple Compression on Apple platforms"]
    ZF --> ZLIB["CZLib / system zlib fallback"]
    NOTE["Inferred runtime edges are based on source call sites"] -.-> APP
~~~

**Verified division:** SideSign imports libdeflate in Sources/Archiver/Archive.swift and invokes only CRC-32, compressor
allocation/bound/compress, and raw deflate decompression symbols. The ZIP record parser, entry model, path handling,
local-header reads, central-directory writes, and EOCD writes are SideSign code. ZIPFoundation independently implements
the ZIP container and selects Apple's Compression framework when importable or CZLib otherwise. Sources: SideSign
Package.swift:46-57; SideSign Archive.swift:9-22, 24-34, 198-247, 336-562; libdeflate Package.swift:20-51; ZIPFoundation
Package.swift:4-26; ZIPFoundation Data+Compression.swift:13-23, 96-99, 163-167.

**Not found:** no direct ZIPFoundation import or call in SideSign, the SideStore app's IPA/backup callers, or the
AltSideStore app's corresponding callers. In the inspected Swift trees, imports are in Minimuxer Mounter.swift and
MinimuxerImpl.swift; actual calls are one unzipItem and one zipItem. The app archive helpers are SideSign's FileManager
extension.

### 4.1 Integration graph

* SideStore and AltSideStore IPA and backup paths → SideSign FileManagerZip → SideSign ZIP32 Reader/Writer → libdeflate
  primitives.
* Minimuxer pre-iOS-17 DDI ZIP extraction and zipped profile dump → ZIPFoundation.
* SideSign ODA provider-library download → SideSign custom ZIP extractor, not ZIPFoundation.
* ZIPFoundation's native compression backend is platform-selected. It is not linked to libdeflate in the inspected
  package.

## 5. libdeflate Source Inventory

The exact source is version 1.26 in the inspected header. The SwiftPM package is a C target rooted at the repository,
compiling sources under lib and publishing the include header; its declared platforms are iOS 14, macOS 11, tvOS 14,
watchOS 7 and visionOS 1. It declares GNU11 and no separate third-party package dependency. The CMake build
independently exposes options for static/shared builds, compression, decompression, zlib, gzip and tests; those CMake
options do not prove which SwiftPM artifacts were emitted. Sources: ref/sources/libdeflate/Package.swift:11-51;
ref/sources/libdeflate/libdeflate.h:15-17; ref/sources/libdeflate/CMakeLists.txt:40-56, 187-252.

### 5.1 API and algorithms

* Compression: libdeflate_alloc_compressor accepts levels -1 through 12; level 0 emits uncompressed DEFLATE blocks. The
  C API supports raw DEFLATE, zlib-wrapped DEFLATE and gzip formats. The caller allocates output storage and calls the
  matching bound/compress functions. A zero result means the output buffer was insufficient or compression did not fit.
  Header contract: libdeflate.h:40-116.
* Decompression: a separately allocated opaque decompressor supports raw DEFLATE, zlib and gzip entry points. Results
  distinguish success, invalid/corrupt/unsupported stream, short output and insufficient space. The output buffer is
  caller-owned; on failure its contents are undefined. Header contract: libdeflate.h:169-259.
* Checksums: CRC-32 and Adler-32 functions exist in the public C API. SideSign reaches CRC-32 only. libdeflate.h:325
  onward; SideSign Archive.swift:198-205, 235-243.
* No ZIP parser, central directory, filename handling, path policy, filesystem API, archive metadata, ZIP64, ZIP
  encryption or archive-level resource limit is supplied by libdeflate. **Verified** by its public header/API and the
  separate SideSign parser/writer.

### 5.2 Native implementation, memory, and concurrency

The C tree includes DEFLATE compression/decompression, CRC and Adler code, shared utilities, and x86/ARM/RISC-V-specific
implementation headers and CPU-feature selection. The package compiles the lib directory, not the command-line programs,
tests or scripts. CMake includes architecture-specific source selection and compiler/assembler detection; SwiftPM does
not run that CMake configuration. Source inventory: Package.swift:26-48; CMakeLists.txt:135-252;
lib/{deflate_compress.c,deflate_decompress.c,crc32.c,adler32.c}; lib/{x86,arm,riscv}/.

The C API returns opaque allocator-owned compressor/decompressor pointers and requires corresponding free calls. Its
header explicitly says one compressor or decompressor instance is not safe for concurrent use by multiple threads;
separate instances may be used concurrently. libdeflate.h:49-58, 154-160, 170-182, 317-323.

In SideSign, input/output raw pointers are obtained inside synchronous Data/array unsafe-buffer closures; the
compressor/decompressor is freed with defer. No C pointer is retained by the caller after the call. Archive.swift:
200-202, 209-227, 235-238, 445-463. This is **Verified source lifetime discipline**, not dynamic memory-safety evidence.
libdeflate's own allocation pressure, CPU dispatch on target devices, integer edge cases and compiler configuration were
not runtime-tested.

### 5.3 Error and caller obligations

SideSign turns allocation failure into Archive.Error.readFailed for a decompressor. It turns non-success decompression
or wrong output length into corruptArchive. For compression, failure to allocate a compressor or get a usable compressed
result silently falls back to stored bytes. Archive.swift:209-233, 444-465. The caller chooses the declared uncompressed
output allocation before decompression and must impose its own size limits. SideSign does not.

### 5.4 Package inventory

The SwiftPM target compiles the C implementation from lib and exposes the public C header. Important implementation
families are lib/deflate_compress.c and lib/deflate_decompress.c; lib/crc32.c and lib/adler32.c; lib/zlib_compress.c,
lib/zlib_decompress.c, lib/gzip_compress.c and lib/gzip_decompress.c; common utility/dispatch code; and the x86, ARM and
RISC-V implementation headers. Package.swift excludes programs and scripts. libdeflate.h is the caller contract; it does
not declare a Swift wrapper layer with archive semantics.

## 6. ZIPFoundation Source Inventory

The package targets Swift 4/4.2/5 language modes and declares macOS 10.11, iOS 9, tvOS 9 and watchOS 2 minimums. Its
product comprises the Swift sources under Sources/ZIPFoundation. On platforms where Compression imports, the manifest
has no CZLib target; otherwise it declares a CZLib system library, pkg-config zlib, and brew/apt providers. Sources:
Package.swift:1-26; Sources/CZLib/module.modulemap:11-15; Sources/CZLib/shim.h:11-28.

The public Archive API reads, creates and updates ZIP files and in-memory ZIP data. FileManager.zipItem/unzipItem
provide filesystem convenience methods. The container supports stored and deflated files, directories and symlinks;
ZIP64 metadata and data descriptors; CRC-32; UTF-8 flag or legacy CP437 decoding; file attributes;
progress/cancellation; and streaming provider/consumer APIs. Encrypted entries are filtered out by Entry initialization.
It does not expose gzip as an archive method. Sources: Archive.swift:30-56, 63-108, 173-212; Entry.swift:18-45, 103-110,
113-165, 218-228; Data+Compression.swift:17-38.

ZIPFoundation defaults to 16 KiB buffers. File extraction streams decompressed chunks to a consumer and then to a FILE
opened for the destination; writing reads source data in chunks. Its in-memory Archive initializer necessarily
receives/retains a Data backing store. Sources: Archive.swift:13-21, 184-212; Archive+Reading.swift:76-119;
Archive+Helpers.swift:17-43; Archive+Writing.swift:32-98.

The archive object owns a mutable FILE pointer/cursor and iterator state, and extraction seeks that same file handle.
Neither Archive nor Entry declares Sendable or an actor/lock contract. Do not share one Archive instance across
simultaneous cursor operations. This is **Inferred from mutable shared state and fseeko/fread usage**. Sources:
Archive.swift:56-61, 131-155, 214-255; Data+Serialization.swift:37-47.

### 6.1 Parser, writer and platform internals

ZIPFoundation walks central-directory entries through FILE reads rather than loading the entire central directory into
one Data value. It supports ZIP64 extra fields and EOCD records, and writer paths emit ZIP64 when 16/32-bit limits are
exceeded. Sources: Archive.swift:218-255; Entry+ZIP64.swift:25-63; Archive+ZIP64.swift:20-47, 145-154;
Archive+Helpers.swift:80-196.

Apple platforms use Compression stream APIs; the non-Apple branch uses zlib streaming with raw-DEFLATE window settings.
CRC is delegated to zlib where importable and otherwise uses a local table. The exact Apple runtime behavior and
version-specific codec edge cases were not exercised. Sources: Data+Compression.swift:50-59, 68-93, 96-151, 163-260.

The package's file ZIP APIs use Foundation and POSIX FILE operations. Filesystem semantics depend on the OS, Foundation
URL behavior and the destination filesystem. ZIPFoundation's code can propagate ArchiveError, CocoaError and POSIXError;
there is no consumer-configurable expansion quota or filesystem-root handle API in the audited surface.

### 6.2 Internal source map

| Source family                                                                                                               | Responsibility                                                      |
|-----------------------------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------|
| Archive.swift, Archive+BackingConfiguration.swift, Archive+MemoryFile.swift                                                 | Archive state, file/memory backing, cursor and EOCD open            |
| Entry.swift, Entry+Serialization.swift, Entry+ZIP64.swift, Archive+ZIP64.swift                                              | Entry model, ZIP headers, extra fields, descriptors and ZIP64       |
| Archive+Reading.swift, Archive+Helpers.swift, Data+Serialization.swift                                                      | Streaming extraction, checksums, file reads and consumers           |
| Archive+Writing.swift, Archive+Helpers.swift, FileManager+ZIP.swift                                                         | Streaming entry/archive writes, filesystem zip/unzip orchestration  |
| Data+Compression.swift, Data+CompressionDeprecated.swift                                                                    | Apple Compression / CZLib codec and CRC implementations             |
| Date+ZIP.swift, Archive+Progress.swift, URL+ZIP.swift                                                                       | DOS timestamps, progress and temporary replacement-directory helper |
| Archive+Deprecated.swift, Archive+ReadingDeprecated.swift, Archive+WritingDeprecated.swift, FileManager+ZIPDeprecated.swift | Compatibility APIs; not a separate archive engine                   |
| Sources/CZLib/module.modulemap, shim.h                                                                                      | Non-Apple system zlib module                                        |

ZIPFoundation's Tests tree includes CRC and corrupt-file cases, ZIP64 round trips, progress/cancellation, file
attributes, unzip errors, and an uncontained-symlink test that checks the default rejection and separately opts into the
unsafe behavior. These are named test cases, not evidence that they pass: `ZIPFoundationFileManagerTests.swift:145-163`,
`ZIPFoundationReadingTests.swift:112-185, 270-286`, and `ZIPFoundationFileManagerTests+ZIP64.swift:33-103`. None was run
here. The exact test suite still needs target-OS execution and adversarial additions for quotas, path races, truncation
and signing semantics.

## 7. SideSign Archive Implementation

### 7.1 Reader and extractor

Archive.Reader.open checks that a path exists, opens a FileHandle, parses the central directory once into an in-memory
array of Entry values, and closes the handle in deinit. It exposes cursor-style iteration, entries (), readCurrentFile
() and extractCurrentFile (to:). Archive.swift:64-147.

The parser scans at most the final 65,558 bytes for an EOCD signature, reads the 16-bit total-entry field and 32-bit
central-directory size/offset, and loads the entire central directory into Data. It bounds central-directory start+size
by file size and validates a central-entry signature and filename range, but breaks rather than throws for several
malformed/truncated entry conditions and returns entries parsed so far. It does not confirm parsed count equals declared
count or that the central directory ends exactly at the EOCD. Archive.swift:250-323.

For an entry, the reader seeks to the central-directory local-header offset, reads 30 bytes, checks the local-header
signature, then uses local filename/extra lengths to locate the payload. It reads the full central-directory-declared
compressed size into Data. For method 0 it returns those bytes; for method 8 it allocates Data of the full declared
uncompressed size and calls libdeflate raw deflate, requiring success and exact output size. CRC is only checked when
the declared value is nonzero, for both stored and deflated entries. Unsupported methods become corruptArchive.
Archive.swift:140-247.

The parser does not compare the local filename, method, flags, CRC or local sizes with the central-directory entry; it
uses the central name for destination and local lengths for data offset. The raw DEFLATE call does not request the
actual consumed input length, so trailing compressed bytes are not shown to be rejected. These are **Verified omissions
in this call path**; whether a particular inconsistent archive is accepted depends on the exact values and library
behavior.

### 7.2 Extractor façade and app staging

FileManager.unzipArchive opens Reader, iterates names, skips names beginning with __MACOSX, then constructs outputURL by
appending the untrusted name to directoryURL. It creates directories or parent directories and writes each file. No path
normalization, absolute-path rejection, path-component validation, resolved containment check, duplicate-name preflight,
size budget or symlink-safe root is present. Sources: FileManagerZip.swift:21-72; Archive.swift:149-170.

Archive.Entry.isDirectory detects a trailing slash or the POSIX directory type bits. It has no symlink entry type.
Extraction treats a ZIP symlink's payload as a regular file, not a recreated symlink. Archive.swift:26-43, 156-170. A
pre-existing symlink in the destination's parent path can still redirect ordinary file operations; no
filesystem-resolved containment guard exists.

unzipAppBundle calls unzipArchive over the full archive, requires a Payload directory, finds the first immediate child
whose name ends in .app case-insensitively, moves that app to the extraction root, removes the entire Payload directory,
and returns the moved URL. It does not enforce exactly one .app, reject extra payload items, prevalidate required IPA
structure, or roll back on failure. FileManagerZip.swift:75-101.

### 7.3 Writer and repackaging

Archive.Writer.create deletes an existing destination on a best-effort basis, creates a new file and opens a mutable
FileHandle. addFile reads each whole file into Data, retrieves POSIX permissions/date, and calls writeEntry. writeEntry
optionally allocates a libdeflate compressor/output bound for compression levels above zero; if compression is not
smaller, it stores raw bytes. It writes a ZIP32 local header and payload and appends an in-memory central record.
Sources: Archive.swift:336-417, 419-510.

close writes all central entries and a ZIP32 EOCD, narrows offsets and counts to UInt32/UInt16, synchronizes and closes
the handle. There is no ZIP64 writer or explicit count/name/size/offset preflight in this implementation. Archive.swift:
512-562. Exact Swift conversion behavior at the overflow boundary is not runtime-tested; oversized conversions can trap
rather than return the public Archive.Error.

FileManager.zipAppBundle deletes an existing sibling IPA, creates a Writer, enumerates a symlink-resolved bundle tree,
writes under Payload/<App>.app/, reads regular files, writes directory records, and returns the IPA URL. It does not
explicitly call writer.close (); Writer.deinit calls try? close (), suppressing finalization/sync errors. The API can
return after a swallowed close failure. It resolves filesystem symlinks and only keeps canonical paths with a lexical
base prefix, so original symlink identity/target semantics are not preserved by the writer. Sources:
FileManagerZip.swift:121-172; Archive.swift:356-367, 363-367, 512-561.

zipDirectory removes an existing destination, enumerates files and explicitly calls close, so close failures propagate
on its normal path. If the enumerator is nil it returns early and deinit performs best-effort finalization.
FileManagerZip.swift:174-212.

### 7.4 Public API call graph

~~~mermaid
flowchart TD
    IPA["IPA or ZIP caller"] --> FM["FileManager.unzipAppBundle / unzipArchive"]
    FM --> OPEN["Archive.Reader.open"]
    OPEN --> PARSE["parseCentralDirectory: ZIP32 EOCD and central records"]
    FM --> PATH["append entry name to destination URL"]
    PATH --> EXTRACT["Reader.extractCurrentFile"]
    EXTRACT --> READ["read local header, read compressed payload"]
    READ --> METHOD{"method 0 or 8"}
    METHOD -->|store| CRC["libdeflate_crc32"]
    METHOD -->|deflate| DECOMP["libdeflate_deflate_decompress + CRC32"]
    DECOMP --> TREE["staged bundle tree"]
    TREE --> SIGN["AppBundleSigner / CodeSignKit signs tree"]
    SIGN --> ZIP["FileManager.zipAppBundle"]
    ZIP --> ENUM["enumerate canonical bundle files"]
    ENUM --> WRITER["Archive.Writer local records and central directory"]
    WRITER --> LD["libdeflate CRC32; optional raw deflate"]
    WRITER --> OUT["IPA file"]
~~~

The archive functions are verified. The exact end-to-end arrow sequence is caller-dependent and therefore **Inferred**.
SideStore can install a directory directly; optional IPA creation is controlled by its pipeline settings. See sections 9
and 16.

## 8. Minimuxer and ZIPFoundation Integration

### 8.1 Pre-iOS-17 DDI ZIP extraction

Mounter.loadPre17Image builds local DMG/signature paths under docsPath/DMG. If either is missing, it fetches the version
map, downloads a ZIP to dmg.zip, removes/recreates a tmp destination, and calls FileManager.unzipItem (at:to:). It
searches immediate extracted directories for DeveloperDiskImage.dmg and its signature, then moves the files into the DMG
cache. A defer removes dmg.zip and tmp on return or throw. Mounter.swift:89-155.

The archive source is a URL selected from the fetched iOS-version map. The code does not pin an archive digest or
authenticate the ZIP before extraction in this function; it depends on the source transport and subsequent downstream
behavior. The app's remote source behavior was inspected statically only. ZIPFoundation's unzipItem checks each entry
path lexically, extracts using default CRC checking and default symlink rejection, and can leave partial files until the
caller's defer removes tmp. FileManager+ZIP.swift:84-134; Mounter.swift:108-145.

ZIPFoundation is **not found** in the post-iOS-17 image path: it downloads Image.dmg, trustcache and manifest files
directly and returns their Data. Mounter.swift:158-172.

### 8.2 Provisioning-profile ZIP creation

MinimuxerImpl.dumpProfiles (mode: .zip) asks the selected gateway to dump profiles into a UUID-named temporary
directory, then calls FileManager.zipItem with shouldKeepParent false. The created archive is placed under docsPath with
a timestamped name. A defer removes the temporary directory. The output is a local device-service dump, not an IPA.
MinimuxerImpl.swift:483-504.

ZIPFoundation's zipItem checks that the source exists and output does not, then opens create mode and adds each
directory descendant or the single file. Its default method is stored; the call site does not override it.
FileManager+ZIP.swift:17-82. A ZIP error is thrown through Minimuxer's typed operation wrapper, but archive creation has
no byStore transaction/rollback guarantee.

### 8.3 ZIPFoundation consumer call graph

~~~mermaid
flowchart TD
    APP["SideStore app operation"] --> MM["Minimuxer API"]
    MM --> MOUNT["Mounter.loadPre17Image"]
    MOUNT --> REMOTE["Downloaded pre-iOS-17 DDI ZIP"]
    REMOTE --> UNZIP["FileManager.unzipItem"]
    UNZIP --> CHECK["Lexical entry containment + symlink target policy"]
    CHECK --> EXTRACT["ZIPFoundation streaming entry decoder"]
    EXTRACT --> TMP["UUID tmp directory"]
    TMP --> MOVE["Move DMG and signature into DMG cache"]
    MOUNT --> DEFER["defer removes ZIP and tmp"]
    MM --> DUMP["dumpProfiles(mode: .zip)"]
    DUMP --> GW["Gateway writes profiles to UUID temp directory"]
    GW --> ZIP["FileManager.zipItem, shouldKeepParent false"]
    ZIP --> OUTPUT["Timestamped profile ZIP in docsPath"]
    GW --> CLEAN["defer removes temp directory"]
~~~

### 8.4 Operations not using ZIPFoundation

**Not found after targeted searches** in the pinned SideStore and AltSideStore Swift source trees:

* IPA download/import/extraction, signing, repackaging and app installation.
* Profile-only app refresh.
* Pairing record or lockdown plist handling.
* App backup archive creation and restore ZIP import.
* SideSign ODA library extraction.

Those paths use SideSign helpers or other formats. The app's ZIP backup import and export route uses SideSign's
zipDirectory/unzipArchive; profile-only refresh installs provisioning profiles through Minimuxer and has no IPA/ZIP
step. Sources: SideStore ImportExport.swift:161-196; AltStore MyAppsViewController.swift:1646-1647; SideStore
RefreshAppOperation.swift:13-67; docs/ref/SIDESTORE.md refresh flow; docs/ref/MINIMUXER.md profile API matrix. Pairing
record files are not shown as ZIPs in the targeted Swift call-site search.

## 9. SideStore and AltSideStore Consumer Comparison

The pinned SideSign archive implementation files (`Archive.swift` and `FileManagerZip.swift`) are byte-identical between
SideStore and AltSideStore. The compared archive call-site ranges for IPA download, IPA creation, pipeline dispatch,
transfer, fingerprinting, backup import/export and resource browsing also match. Some whole application files differ in
unrelated byStore branding or comments, so this is a range-level archive comparison, not a claim that all files are
identical. One relevant signing-pipeline difference is material: AltSideStore's `ResignAppOperation` rejects an empty or
unauthorized profile set before signing and emits diagnostics; the SideStore version lacks that guard. This changes
signing admission, not ZIP parsing/extraction/reconstruction. Sources: SideStore and AltSideStore SideSign
Archive.swift:24-601 and FileManagerZip.swift:21-212; matching call-site ranges in DownloadAppOperation.swift:182-223,
CreateIpaOperation.swift:12-42, PipelineExecutor.swift:142-174, SendAppOperation.swift:25-49, ArchiveFingerprint.swift:
13-53, 96-112, ImportExport.swift:161-196, BundleResourceBrowserView.swift:329-340; AltSideStore
ResignAppOperation.swift:193-209 compared with SideStore ResignAppOperation.swift:190-202.

| Operation                      | Trigger/input                   | Archive path                                            | Trust and effect                                                                                                                                                                                                                                                                                   |
|--------------------------------|---------------------------------|---------------------------------------------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| IPA import for install         | Local or downloaded IPA         | DownloadAppOperation → SideSign unzipAppBundle          | User or store supplied; untrusted until validated; stages app and preserves/copies IPA separately. SideStore DownloadAppOperation.swift:182-223                                                                                                                                                    |
| App resign                     | Staged app directory            | SideSign AppBundleSigner; not an archive operation      | Writes profile/plist/signature files into tree; it does not extract or package ZIP itself. AltSideStore additionally checks profile/team/certificate authorization before the signer call and emits diagnostics. CodeSignerAPI.swift:63-80, 141-160; AltSideStore ResignAppOperation.swift:193-209 |
| Optional resigned IPA creation | Resigned app directory          | SideSign zipAppBundle                                   | Output is unsigned by any archive-level signature; reconstructs Payload tree. CreateIpaOperation.swift:24-42                                                                                                                                                                                       |
| Install/transfer               | Signed app tree or optional IPA | Minimuxer/device gateway                                | Device handoff is separate from local archive processing. SendAppOperation.swift:25-49; install pipeline in InstallAppOperation.swift                                                                                                                                                              |
| App metadata lookup            | Candidate IPA                   | SideSign Reader.readCurrentFile for matching Info.plist | Reads one declared-size entry fully into Data; not a filesystem extraction. AppManager.swift:488-511                                                                                                                                                                                               |
| Archive fingerprint            | Local IPA/ZIP                   | SideSign Reader.entries only                            | Hashes name/size/CRC metadata, not decompressed bytes; fallback hashes full archive if not parseable. ArchiveFingerprint.swift:13-53, 96-112                                                                                                                                                       |
| Backup import ZIP              | User-selected ZIP               | SideSign unzipArchive                                   | User-controlled ZIP entries extracted into backup destination; no containment in SideSign. ImportExport.swift:161-196                                                                                                                                                                              |
| Backup export                  | App backup directory            | SideSign zipDirectory                                   | Local app data is packaged; output overwrite is destructive at destination. MyAppsViewController.swift:1646-1647; FileManagerZip.swift:174-211                                                                                                                                                     |
| SideBackup helper staging      | Bundled SideBackup.ipa          | SideSign unzipAppBundle                                 | Bundled input but same extraction code; operation mutates only a temporary copy before signing. StageBackupAppOperation.swift:43-60                                                                                                                                                                |
| Bundle resource browser        | User/device IPA                 | SideSign unzipAppBundle                                 | Extracts to a temporary UI directory and reads bundle resources. BundleResourceBrowserView.swift:329-340                                                                                                                                                                                           |

The archive fingerprint is a version-comparison convenience, not a content authentication mechanism: different payload
bytes can share the same path, size and CRC values, and the metadata itself is attacker-controlled. No security consumer
of this fingerprint was established here.

### 9.1 SideSign CLI

SideSign CLI also routes IPA signing, verify, display, extension handling and explicit archive commands through
unzipAppBundle and zipAppBundle, with UUID temp directories and defer cleanup in several operations. Its archive API
does not change for CLI usage. Sources: CLI/CommandHandler.swift:90-165, 216-245, 274-284, 426-495.

### 9.2 Remote ODA provider ZIP

SideSign's AnisetteDataManager accepts inline Base64 or a URL payload, downloads data, optionally compares it to an
expected SHA-256, logs a mismatch but proceeds, writes a UUID ZIP, and calls unzipArchive into the configured library
directory. The temp ZIP is removed with defer; extracted files persist. AnisetteDataManager.swift:612-655, 658-678. This
is an important remote untrusted archive consumer of SideSign's uncontained extractor.

## 10. ZIP Parsing and Format Validation

| Format feature                | SideSign custom parser/writer                                                                                                         | ZIPFoundation                                                                                                                                                              |
|-------------------------------|---------------------------------------------------------------------------------------------------------------------------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| Local header                  | Checks 0x04034b50, reads 30 bytes and local name/extra lengths; does not compare local and central names/method/flags/sizes           | Parses local header struct at central offset; Entry uses local compression method but path and most sizes from central record; cross-field consistency is not demonstrated |
| Central directory             | Reads EOCD 16/32-bit count/size/offset; loads whole CD; validates signatures and filename range; can break and return partial entries | Iterates central structures by offset and count; validates serialized field lengths/signatures and parses extra fields                                                     |
| EOCD                          | Bounded scan of last 65,558 bytes; first reverse signature candidate is accepted without checking comment length or exact end         | Scans backward one byte at a time from EOF until EOCD; scan is unbounded by the ZIP comment limit and can do repeated seek/read operations across a large malformed file   |
| ZIP64                         | **Not supported**; sizes, offsets and entry counts are ZIP32 fields                                                                   | Supports ZIP64 extra fields, descriptors and EOCD metadata, subject to implementation assumptions                                                                          |
| Data descriptors              | No general-purpose bit/descriptor handling; uses central sizes                                                                        | Handles flag bit 3 and reads ordinary or ZIP64 descriptor at calculated payload end                                                                                        |
| Store / deflate               | Methods 0 and 8 only                                                                                                                  | Methods 0 and 8 only                                                                                                                                                       |
| Encryption                    | No encrypted flag rejection or decryption                                                                                             | Encrypted central entries are discarded by Entry.init; ZIP encryption is not supported                                                                                     |
| CRC                           | Checked only when expected CRC != 0                                                                                                   | Checked by default in unzipItem after extraction; caller may request skipCRC32                                                                                             |
| Names                         | Decodes UTF-8, with replacement fallback; ignores legacy encoding flags                                                               | UTF-8 flag or CP437 default; optional caller encoding                                                                                                                      |
| Duplicates                    | No duplicate preflight; output writes occur in central-directory iteration order                                                      | ZIP format allows duplicates; path subscript returns first; unzipItem processes every entry, later entries encounter existing-path behavior                                |
| Directory detection           | Slash suffix or POSIX directory bits                                                                                                  | Slash suffix and creator-OS external attributes; supports symlink type                                                                                                     |
| External attributes           | Reads POSIX type/mode bits for directory and permission handling                                                                      | Parses Unix/macOS attributes; defaults to 0644 files/0755 directories                                                                                                      |
| Extra fields/comments         | Skips lengths; no semantic parse                                                                                                      | Parses ZIP64 extra fields; retains comments/extra data for archive update; arbitrary extra field policy not a security boundary                                            |
| Multipart/unsupported methods | No support                                                                                                                            | No multipart support identified; unknown compression method throws at extraction                                                                                           |
| Overlap / local data bounds   | No explicit check that local data region is disjoint from central directory or other entries; exact short reads fail                  | No complete file-region overlap analysis found in audited iterator/extract path; fseek/read and stream/CRC failures provide partial validation only                        |

Evidence: SideSign Archive.swift:178-247, 250-323; ZIPFoundation Archive.swift:218-255, 275-313; Entry.swift:47-110,
113-165; Entry+Serialization.swift:115-150; Entry+ZIP64.swift:42-63; Archive+ZIP64.swift:26-47, 77-92;
FileManager+ZIP.swift:108-133.

Malformed archives must not be treated as fully rejected simply because open succeeded. SideSign can produce a partial
entry list; ZIPFoundation's iterator returns nil on unreadable structures but does not preflight the whole archive
before callers act. ZIPFoundation's parser handles ZIP64 but its scan code assumes a fixed-length ZIP64 EOCD record
immediately before the locator and its record initializer reads the fixed 56-byte base without consuming the extensible
sector. ZIPFoundation Archive.swift:300-313; Archive+ZIP64.swift:26-39, 77-92. Standard ZIP64 archives with extensible
data sectors need explicit compatibility testing.

## 11. Extraction Path Security

### 11.1 SideSign

SideSign's path is direct: archive filename → directoryURL.appendingPathComponent (name) → filesystem creation/write.
There is no canonicalization or containment guard before either directory or file creation. FileManagerZip.swift:28-60;
Archive.swift:149-169. Entries containing parent components such as ../ can therefore name paths outside the intended
staging root if Foundation and filesystem resolution preserve the traversal semantics. An absolute or unusual path may
be transformed differently by URL APIs; test it on each supported OS. The omission is **Verified**; an exact device
escape is **Unverified**.

SideSign does not decode percent-escapes explicitly, normalize Unicode, reject backslashes or drive-like components,
reject repeated separators, reject dot components, or canonicalize paths before filesystem use. Ordinary POSIX
backslashes are not path separators; on current Apple filesystems, drive-like syntax is not a volume escape. These
platform consequences are **Inferred**, not runtime tested.

Even a lexical check would not protect against pre-existing destination symlinks or symlink replacement between
validation and open. SideSign has no such check and uses FileManager path-based create/write operations. Its symlink
entries are materialized as regular files, but existing symlinks in destination ancestors remain a separate issue.

### 11.2 ZIPFoundation

FileManager.unzipItem appends each entry path and calls URL.isContained (in: destinationURL) before extraction. The
check standardizes the parent and candidate, sanitizes repeated double slashes, and uses a slash-terminated standardized
parent prefix. It was added specifically to address a leading-slash plus parent-component bypass described in its own
source comment. FileManager+ZIP.swift:108-124, 351-372. This is stronger than SideSign's unchecked path append.

The check remains URL-string / lexical path containment. It does not open a root directory descriptor, walk path
components with O_NOFOLLOW, or guarantee that the filesystem path remains beneath the root after a symlink/race. Entry
paths with case-folding or Unicode-normalization collisions are not rejected in a preflight pass. It uses itemExists
followed by fopen for files, so a concurrent replacement between check and open is a TOCTOU condition. Sources:
FileManager+ZIP.swift:33-45, 94-124, 138-145; Archive+Reading.swift:31-45.

ZIPFoundation symlink extraction converts payload bytes to a UTF-8 target, rejects targets outside the symlink's parent
unless allowUncontainedSymlinks is true, creates the parent structure and creates the link. FileManager.unzipItem
defaults allowUncontainedSymlinks false. Archive+Reading.swift:53-73; FileManager+ZIP.swift:90-96, 119-125. This is
lexical target validation, not resolved containment through pre-existing symlinks or symlink chains. Its API offers an
opt-out that byStore must never enable for untrusted input.

### 11.3 Trust boundaries

~~~mermaid
flowchart LR
    USER["User-selected IPA or backup ZIP"] --> U1{{"Untrusted archive bytes"}}
    STORE["Downloaded app IPA"] --> U1
    ODA["Remote ODA provider ZIP"] --> U1
    U1 --> SS["SideSign Reader and FileManager unzip façade"]
    SS --> ROOT1["App-container staging or backup path"]
    DDI["Downloaded pre-iOS-17 DDI ZIP"] --> U2{{"Untrusted archive bytes"}}
    U2 --> ZF["ZIPFoundation FileManager.unzipItem"]
    ZF --> ROOT2["Fresh Minimuxer tmp directory"]
    ROOT1 --> SIGN["Bundle validation and signing boundary"]
    SIGN --> REPACK["SideSign ZIP32 writer"]
    REPACK --> IPA["Rebuilt IPA; not independently verified here"]
    NOTE["Existing SideSign path lacks containment; ZIPFoundation path check is lexical"] -.-> SS
    NOTE -.-> ZF
~~~

Archive inputs from users, app sources and ODA/ DDIs are treated as untrusted at the application boundary. The diagram
distinguishes the current verified callers from the recommended byStore validation boundary; it does not claim the
existing app authenticates each archive before parsing.

### 11.4 Path findings

The most important difference is not that ZIPFoundation proves extraction safe; it does not. It performs a lexical path
check and symlink target check, whereas SideSign's façade performs neither. byStore should reject paths before
filesystem access and avoid path-string writes through attacker-controlled ancestors.

## 12. Symlinks, Permissions, and Filesystem Semantics

SideSign identifies regular files and directories only; archive symlink type bits are not modeled. Extraction writes
symlink payload as ordinary file bytes. The writer resolves symlinks before enumeration and stores canonical target
content/paths when they fall under the canonical root, rather than representing the original link. Permissions are
reduced to the low nine POSIX bits; defaults are 0644 for files and 0755 for directories. Extracted timestamps, owners,
ACLs, extended attributes, resource forks, hard links, and arbitrary ZIP metadata are not restored. Sources:
Archive.swift:26-43, 326-332; FileManagerZip.swift:38-69, 138-168.

ZIPFoundation models .file, .directory and .symlink. It extracts symlink target bytes as UTF-8, and applies attributes
after extraction; symlink attributes use non-traversing APIs on Darwin, while non-Darwin path is a no-op.
FileManager+ZIP.swift:153-190, 220-247; Archive+Reading.swift:53-73. ZIPFoundation's writer records source permissions
and modification dates and handles directory/symlink entries separately. Archive+Writing.swift:51-97;
FileManager+ZIP.swift:220-260.

Executable modes are relevant to app bundles. SideSign preserves low permission bits for files in metadata and defaults
to 0644; it does not synthesize executable permission for an executable whose ZIP external attributes omit it. The
signer may mutate executable content and CodeSignKit re-signs Mach-O, but a missing execute bit can still affect staged
bundle/install semantics. ZIPFoundation transfers ZIP attributes based on creator OS but also defaults missing modes.
Both require exact mode round-trip tests on APFS/iOS filesystem.

Case-insensitive and Unicode-normalizing collisions depend on target filesystem semantics. Neither app does a preflight
collision check across canonicalized path keys. Duplicate paths are also not rejected. This can make archive order
determine which file is present or cause partial extraction errors.

## 13. Resource Exhaustion and ZIP Bombs

| Resource                | SideSign                                                                                      | ZIPFoundation                                                                         |
|-------------------------|-----------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------|
| Archive size            | No cap                                                                                        | No app-level cap                                                                      |
| Central directory       | Entire CD copied into Data, with 32-bit CD size                                               | Read entry-by-entry; EOCD scan can traverse entire archive                            |
| Entry count             | 16-bit count; no independent cap                                                              | ZIP64 count supported; no application cap                                             |
| Filename length         | 16-bit ZIP field                                                                              | 16-bit ZIP field                                                                      |
| Compressed bytes        | Entire compressed entry Data                                                                  | Streamed in default chunks                                                            |
| Decompressed bytes      | Entire declared uncompressed size allocated for method 8; stored returns compressed-size Data | Chunked decoder, but no total decoded-byte or compression-ratio limit                 |
| Ratio / total expansion | No limit                                                                                      | No limit                                                                              |
| Disk writes             | One output per entry; no preflight quota or rollback                                          | One streamed output per entry; no quota or whole-operation rollback                   |
| Nested archives         | No recursion policy; application consumer may later process extracted files                   | No recursive extraction by this library                                               |
| Cancellation / timeout  | Progress count is updated after a file write; no cancellation/timeout check in Reader         | Progress cancellation is checked inside chunk consumers; no time budget               |
| Cleanup                 | Extracted files persist on failure unless caller later removes the whole work directory       | Partial files persist on failure; Minimuxer caller's defer removes its temp directory |

SideSign can allocate from 0 to nearly 4 GiB for a single ZIP32 declared uncompressed size on 64-bit devices, plus
compressed input and app memory. ZIP64 values are not understood. readCurrentFile is whole-entry memory for metadata
consumers such as Info.plist. No maximum total bytes, per-file bytes, entry count, compression ratio, CPU time, or
temporary disk use is identified. Sources: Archive.swift:140-147, 173-244, 275-303; FileManagerZip.swift:21-72.

ZIPFoundation's 16 KiB buffers reduce per-entry transient memory for file-based unzip but do not prevent a decompression
bomb from producing arbitrarily many chunks and consuming disk/CPU. The app can supply a Progress object and consumers
can throw, but the Minimuxer DDI caller supplies none. Data+Compression.swift:103-149, 217-258; Archive+Helpers.swift:
17-43; Mounter.swift:120-130.

The host OS eventually enforces memory and disk availability; that is not a safe application limit. SideSign's
Progress.completedUnitCount is updated after extraction and is not a quota. ZIPFoundation Progress is
progress/cancellation plumbing, not a hard archive policy.

## 14. Compression and Decompression Internals

SideSign method 8 maps to libdeflate_deflate_decompress, i.e. raw DEFLATE. It allocates the expected output buffer
first, provides the whole compressed Data, and compares actual output length to the central-directory declaration. It
does not ask libdeflate for actual consumed input length. Method 0 returns the raw bytes and does not check that
compressed and uncompressed sizes agree. A zero expected CRC skips checksum validation. Sources: Archive.swift:193-247;
libdeflate.h:211-246.

SideSign writing computes CRC over input. It optionally compresses each fully materialized file with raw deflate and
uses compressed output only when nonempty and smaller; otherwise it stores the bytes. It emits UTF-8 flag 0x0800, method
0 or 8, no extra fields, no data descriptor, and ZIP32 sizes/offsets. Sources: Archive.swift:419-509, 520-558.

ZIPFoundation uses streaming chunks. On Apple it uses Compression streams; elsewhere it uses zlib raw-DEFLATE window
settings. It supports only ZIP methods 0 and 8. The archive layer checks CRC after each extracted entry unless
explicitly skipped. In the non-Apple fallback, `decode` assigns `avail_in = bufferSize` rather than the returned chunk's
logical count and does not receive the declared compressed size; a short/truncated input can therefore expose the
inflater to bytes beyond the logical chunk and can fail to advance when no input remains. This is a conditional
portability concern in the zlib branch, not evidence about the Apple Compression path used by the inspected iOS app.
Sources: Data+Compression.swift:17-23, 85-93, 103-149, 217-258; FileManager+ZIP.swift:127-133.

The C and Swift wrappers pass pointer lifetimes synchronously. SideSign frees each opaque libdeflate object with defer.
ZIPFoundation allocates/deallocates Apple Compression buffers with defer and manages zlib streams with
deflateEnd/inflateEnd. Sources: SideSign Archive.swift:209-227, 445-462; ZIPFoundation Data+Compression.swift:105-114,
168-175, 217-222.

Neither CRC-32 nor a valid DEFLATE stream authenticates an IPA. CRC only detects accidental/corrupt data relative to
metadata that may itself be attacker-controlled. Code signing and a trusted source/signature policy are separate
requirements.

## 15. Memory Safety and Concurrency

### SideSign

* Reader retains a mutable FileHandle and currentIndex; extraction mutates the shared file cursor using seek/read.
  Writer mutates FileHandle, currentOffset, centralDirectoryEntries and isClosed. No synchronization or Sendable
  declaration is shown for either. Do not perform concurrent operations on the same instance. Archive.swift:64-79,
  105-113, 178-193, 336-367.
* Each entry extraction allocates full compressed and/or uncompressed Data. No cancellation check exists inside
  decompression. Failure can leave earlier output files and any created directory tree.
* Writer.addFile reads full source Data, then may hold a full compression bound array and another compressed Data at the
  same time. Memory demand grows with file size.
* Writer deinit best-effort closes and suppresses close errors. Reentrancy, task cancellation, and simultaneous writes
  to the fixed sibling IPA are not guarded.

### ZIPFoundation

* Archive uses a single mutable FILE cursor. Iteration, entry reads and writes seek the same object. Concurrent access
  to one Archive is not declared safe.
* File data is streamed, but the in-memory Archive initializer retains complete backing Data and central metadata/entry
  references remain resident.
* File extraction checks item existence, creates parents, opens destination with fopen ("wb+"), then streams chunks. No
  exclusive no-follow open or directory-descriptor traversal is exposed in FileManager.unzipItem. A race or symlinked
  ancestor can change the actual destination.
* Decoder cancellation is observed at chunk delivery. There is no explicit timeout or outer cancellation contract in the
  Minimuxer call.
* Errors during a current file can leave it partially written. CRC comparison occurs after extraction; a bad checksum
  can therefore leave the completed bad file and prior files until caller cleanup.

These are source-level behaviors and inferred race opportunities. No sanitizer, concurrency test, fault injection,
memory profile or OS race experiment was run.

## 16. IPA Signing and Archive Reconstruction

~~~mermaid
sequenceDiagram
    participant Input as Downloaded or selected IPA
    participant Stage as SideSign unzipAppBundle
    participant Tree as Temporary app bundle tree
    participant Sign as SideSign AppBundleSigner
    participant CS as CodeSignKit signer and resource sealer
    participant Pack as SideSign zipAppBundle
    participant Device as Minimuxer or export handoff
    Input ->> Stage: ZIP32 parse and extract entries
    Stage ->> Tree: Payload/App.app directory
    Tree ->> Sign: AppBundle model and embedded profile writes
    Sign ->> CS: sign Mach-O and resources in bundle tree
    CS -->> Tree: Mutated signed bundle tree
    Tree ->> Pack: Optional IPA creation
    Pack ->> Device: Optional archive transport or export
    Tree ->> Device: Directory transport when IPA mode is not selected
~~~

The extractor, signer and packager are verified individually. Their full concatenation depends on the selected
operation/pipeline mode; the sequence diagram is an **Inferred** flow, not a claim that every install repackages an IPA.
SideStore's CreateIpaOperation only runs when resigned-IPA preference or export is enabled. CreateIpaOperation.swift:
24-42; ResignAppOperation.swift:24-53, 57-80; PipelineExecutor.swift:142-174; SendAppOperation.swift:25-49.

Signing is performed on a filesystem tree, not on ZIP bytes. SideSign AppBundleSigner writes embedded.mobileprovision
and calls CodeSigner.sign; CodeSignKit rewrites Mach-O and resource metadata, as documented by docs/ref/SIDESIGN.md and
docs/ref/CODESIGNKIT.md. SideSign Sources/CodeSigning/CodeSignerAPI.swift:86-160, 211-220. Repackaging occurs afterward
and reads the then-current tree.

Archive behaviors that can invalidate signing assumptions:

1. Different duplicate paths or path normalization collisions can make the extracted tree differ from what a caller
   expects.
2. Unchecked traversal can write entries outside the signing staging root; those files may not be signed, while a staged
   tree can be incomplete or redirected.
3. SideSign's writer resolves symlinks and does not preserve original symlink records; it can produce different
   path/content semantics from the tree signer saw.
4. POSIX executable bits and directory modes can be dropped or defaulted when source archive attributes are missing.
5. The packager does not independently reopen and validate its output IPA, compare its file tree with the signed tree,
   or invoke CodeSignKit's verifier on the reconstructed archive.
6. A concurrent mutation between signing and packaging can result in bytes different from those signed.
7. Malformed/truncated ZIP metadata can cause incomplete or ambiguous extraction before signing.
8. CRC-32 is not a signature and cannot establish origin or signed-content identity.

No IPA-specific structure validation is performed beyond looking for a Payload directory and moving the first immediate
.app entry. Archive ordering does not appear to be a required signing property in the source, but duplicate entries and
filesystem ordering can make the resulting bundle tree order-dependent. This requires fixture/runtime validation.

The required acceptance boundary is: validate archive metadata before extraction; stage in a new isolated directory;
reject ambiguous names/duplicates/collisions; apply explicit mode and symlink policy; validate one expected app bundle
and nested bundles; sign; verify the complete staged tree; rebuild; reopen the rebuilt IPA with an independent parser;
compare the archive's logical file set, modes and bytes to the signed tree; run independent code-signature verification
after reconstruction; then separately validate device installation. A successful ZIP API return proves none of the
latter steps.

## 17. Error Handling and Transactional Behavior

| Operation                 | Error behavior                                                                                                                            | Partial-state behavior                                                                                      |
|---------------------------|-------------------------------------------------------------------------------------------------------------------------------------------|-------------------------------------------------------------------------------------------------------------|
| SideSign Reader.open      | Missing/open failures mapped to fileNotFound/readFailed; parser sometimes throws; malformed entry loop may instead return partial entries | No output mutation                                                                                          |
| SideSign unzipArchive     | Archive and FileManager errors propagate; CRC/decompress failures throw                                                                   | Earlier files/directories remain; no rollback                                                               |
| SideSign unzipAppBundle   | Requires Payload and first immediate .app; move/remove errors propagate                                                                   | Extracted tree may remain; after moving first app it removes Payload wholesale                              |
| SideSign zipAppBundle     | File/write errors propagate; destination old IPA removed first                                                                            | Partial output may remain; implicit close errors suppressed by deinit                                       |
| SideSign zipDirectory     | Explicit close throws on normal path                                                                                                      | Existing destination removed first; partial output may remain                                               |
| ZIPFoundation unzipItem   | Parse, path, extraction, cancellation and CRC errors propagate                                                                            | Files already written, and current file may remain after CRC/error; no library-level whole-archive rollback |
| ZIPFoundation zipItem     | Source/destination errors and add failures propagate                                                                                      | Destination archive may be incomplete after a write failure                                                 |
| Minimuxer DDI extraction  | Error propagates through Minimuxer operation wrapper                                                                                      | Caller defer removes the ZIP and tmp directory; moved DDI cache files are outside tmp                       |
| Profile dump ZIP creation | zipItem throws through Minimuxer wrapper                                                                                                  | UUID staging directory removed by defer; output ZIP may be incomplete if zipItem failed                     |

SideSign's deinit cleanup closes the handle, not the output file. try? close () suppresses finalization exceptions.
close () marks isClosed before writing final records, so a failure midway is not retried. Archive.swift:363-367,
512-562.

ZIPFoundation's write addEntry rolls back specifically on cancelledOperation but its catch path does not demonstrate
rollback for arbitrary provider, I/O or serialization errors. Its remove operation stages a replacement archive, then
attempts replaceItemAt with remove+move fallback. Archive+Writing.swift:120-173, 183-262. Those semantics are not used
for the app IPA writer in this ecosystem.

No archive layer implements a transaction spanning extraction, signing, output reconstruction and installation. Treat
these as multiple operations with caller-owned cleanup and validation.

~~~mermaid
flowchart TD
    OPEN["Open archive and enumerate entries"] --> WRITE["Write entry files sequentially"]
    WRITE --> OK{"All entries, CRC and finalization succeed?"}
    OK -->|Yes| READY["Caller may validate staged tree or output"]
    OK -->|No| ERROR["Throw or report archive error"]
    ERROR --> PARTIAL["Earlier and current partial files may remain"]
    PARTIAL --> SIDE["SideSign caller-owned destination; no archive rollback"]
    PARTIAL --> BACKUP["Backup import may leave partial destination state"]
    PARTIAL --> DDI["Minimuxer defer removes its ZIP and tmp directory"]
    WRITER["SideSign zipAppBundle finalization"] --> SWALLOW["deinit uses try? close; partial IPA may remain"]
    READY --> CLEAN["Caller cleanup or verified promotion"]
~~~

The cleanup branches reflect the inspected consumers: SideSign's CLI has temporary-directory defer cleanup, the backup
import writes into its destination, and Minimuxer removes its DDI ZIP/tmp directory in a defer. No component supplies a
single transaction covering archive parsing through device installation.

## 18. Security Findings and Severity Classification

No P0 finding is supported by this static audit. P1 denotes a high-priority source-level exposure under the stated
untrusted-input condition; it does not assert an OS sandbox escape.

| ID / severity  | Component and confidence                                                                                | Evidence and trigger                                                                                                                                                                                                                                                                                                      | Impact / current mitigation                                                                                                                                                                                                                                                                                                                     | Missing evidence and recommendation                                                                                                                                                                                                                                           |
|----------------|---------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| AR-01 — **P1** | SideSign FileManager.unzipArchive; high confidence source defect                                        | FileManagerZip.swift:28-60 appends archive names directly and performs filesystem creation with no containment check. Trigger: hostile/user-selected ZIP, downloaded IPA, or ODA package containing traversal paths.                                                                                                      | Can write outside the intended staging root within paths available to the app process, potentially altering unrelated app-container files or signing inputs. Existing sandbox limits process authority; CRC/method validation does not constrain path.                                                                                          | Device exploitability, Foundation normalization and exact reachable files require fixtures. Block untrusted extraction through this façade. Add strict path preflight and descriptor-relative no-follow extraction; test traversal, absolute names and pre-existing symlinks. |
| AR-02 — **P2** | SideSign parser completeness and size checks; high confidence source behavior, conditional consequences | Archive.swift:214-244 and 275-323 allocate declared sizes, accept CRC=0 without checking, do not require parsed count to match, and do not validate local/central consistency.                                                                                                                                            | Crafted metadata can cause high allocation pressure, partial archive acceptance, or content ambiguity before signing.                                                                                                                                                                                                                           | Exact denial-of-service thresholds and malformed acceptance require fixtures. Add size/entry caps, checked arithmetic, exact structural validation, reject CRC zero unless valid per format policy, and test.                                                                 |
| AR-03 — **P2** | SideSign ZIP32 writer finalization/limits; high confidence source behavior                              | Archive.swift:430-431, 481, 537, 544-555 narrows values; FileManagerZip.swift:121-172 omits explicit close; Writer.deinit suppresses errors.                                                                                                                                                                              | Large/name-heavy trees may trap or yield malformed output; finalization failure may be reported as success. Existing mitigation: zipDirectory explicitly closes on its normal path.                                                                                                                                                             | Boundary behavior and close-failure reproducibility untested. Enforce ZIP32 bounds or implement ZIP64; expose explicit throwing finalize and remove partial output on failure; reopen/verify output.                                                                          |
| AR-04 — **P2** | ZIPFoundation resource exhaustion; high confidence absence of application quotas                        | FileManager+ZIP.swift:94-133 has no max entries/bytes/ratio; Data+Compression.swift streams without output ceiling. Trigger: oversized remote DDI ZIP or bomb.                                                                                                                                                            | Can exhaust time/disk despite bounded chunk memory. Current mitigation: DDI caller removes temp after operation; no limit during work.                                                                                                                                                                                                          | No resource measurement. Add per-entry and total expansion limits plus archive/time budget before file writes; test cancellation and disk full.                                                                                                                               |
| AR-05 — **P2** | ZIPFoundation path race and symlink semantics; medium confidence conditional issue                      | FileManager+ZIP.swift:108-124 checks lexical containment; Archive+Reading.swift:31-73 uses path APIs and symlink creation. Trigger: hostile archive plus pre-existing symlinked ancestor or concurrent filesystem mutation.                                                                                               | Filesystem path can differ from lexically checked path; output can escape destination or collide. DDI destination is newly created temp, which reduces but does not prove away all races.                                                                                                                                                       | Platform-specific resolution/race evidence absent. Extract through root descriptor with no-follow components; test existing symlink chains, archive-created links and concurrent replacement.                                                                                 |
| AR-06 — **P2** | ZIPFoundation malformed-archive parse work, truncation and wide-size conversion; medium confidence      | Archive.swift:275-313 scans backward through file length; Data+Compression.swift:217-258 handles streams; Data+Serialization.swift:74-92 accepts short EOF reads unless ferror is set; Archive+Helpers.swift:17-35 converts ZIP64 UInt64 sizes to Int64 after a check that does not visibly establish an Int64.max bound. | A very large no-EOCD file can cause excessive repeated seeks. ZIP64 values above Int64.max are not explicitly rejected before signed conversion. In the non-Apple fallback only, truncated input can leave a short logical Data chunk paired with `avail_in = bufferSize`; platform-specific memory/termination consequences remain unverified. | No runtime benchmark, hang, invalid-read or boundary fixture. Bound EOCD scan, check against Int64.max before conversion, require exact input progress/EOF handling, fuzz truncated entries and enforce timeouts.                                                             |
| AR-10 — **P2** | ZIPFoundation non-Apple zlib fallback; medium confidence source concern, conditional platform scope     | Data+Compression.swift:217-258 sets `avail_in` to bufferSize, consumes provider chunks without a declared compressed-size bound, and repeats until Z_STREAM_END. Trigger: non-Apple build with a truncated/malformed archive that yields short or empty input.                                                            | Inflater work can read bytes beyond the logical chunk and the outer loop can repeat without progress if input is exhausted before stream end. The inspected SideStore/Minimuxer use is on Apple platforms, so reachability in this app is not established.                                                                                      | No non-Apple build or malformed-input fixture. Set avail_in from actual available bytes, bound reads to the entry's compressed size, and fail on EOF/no progress; add targeted backend tests before any non-Apple use.                                                        |
| AR-07 — **P2** | SideSign Info.plist metadata read; high confidence unbounded allocation                                 | SideStore AppManager.swift:491-500 calls readCurrentFile; Archive.swift:214-227 allocates by declared entry size.                                                                                                                                                                                                         | A huge declared Info.plist can consume memory during app metadata discovery before the full app-install pipeline.                                                                                                                                                                                                                               | Exact UI reachability/threshold unknown. Cap metadata entry size and reject malformed archives before deserialization.                                                                                                                                                        |
| AR-08 — **P3** | SideSign archive fingerprint semantics; high confidence                                                 | ArchiveFingerprint.swift:35-52 hashes sorted path, size and CRC fields, not file payload bytes.                                                                                                                                                                                                                           | The value is not a content-authenticity digest; using it as a security identity would permit CRC collisions/metadata spoofing. It appears used as a comparison utility.                                                                                                                                                                         | Full downstream policy use was not audited here. Keep it out of trust/signature decisions or hash actual content.                                                                                                                                                             |
| AR-09 — **P3** | SideSign license/provenance; high confidence local observation                                          | No license-named file found in pinned SideSign subtree; source headers contain SideStore copyright; this is a targeted local search only.                                                                                                                                                                                 | Redistribution terms for that submodule are not established from this checkout alone. libdeflate and ZIPFoundation have local MIT license text.                                                                                                                                                                                                 | Upstream/legal provenance not researched externally. Resolve license/notice coverage before distribution; preserve all headers and supplied notices.                                                                                                                          |

Recommended order: stop using SideSign extraction on untrusted input; implement path and resource policy; make archive
parsing strict; make output finalization explicit and verifiable; then execute the complete runtime matrix before
shipping.

## 19. Licensing and Source Provenance

| Component       | Local evidence                                                                                                                  | Static conclusion                                                                                                                                        |
|-----------------|---------------------------------------------------------------------------------------------------------------------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------|
| libdeflate      | COPYING includes 2016 Eric Biggers and 2024 Google LLC notices and an MIT-style permission grant; Package.swift compiles source | MIT-style source license text is present; retain it and notices. No binary artifact was separately inspected.                                            |
| ZIPFoundation   | LICENSE says MIT, copyright 2017-2025 Thomas Zoechling; Swift source headers say MIT                                            | MIT license text is present; preserve it when redistributing source or bundled code. System Compression/zlib selection is external platform/system code. |
| SideSign        | Swift sources carry SideStore copyright; targeted filename search found no LICENSE/NOTICE in the pinned SideSign subtree        | License coverage of the standalone dependency is **Unverified** from this checkout. Do not infer a license from a README or parent project.              |
| Minimuxer       | Local LICENSE is GNU AGPL-3.0; Package.swift depends on ZIPFoundation                                                           | Preserve AGPL and third-party MIT notices under the applicable distribution model; this document is not a legal determination.                           |
| byStore project | Root repository keeps AGPL-3.0 and notices under contributor instructions                                                       | Retain project license and dependency notices. Confirm treatment of submodules and binary artifacts before releases.                                     |

SideSign Package.swift declares a static SideSign product; ZIPFoundation declares a library without choosing a
static/dynamic product type; libdeflate's SwiftPM product also omits an explicit type. Build/link products were not
generated or inspected. Source code at the pins was inspected, but changes against upstream remote branches were not
compared because network access and external repository inspection were out of scope. No binary artifact provenance was
established.

Sources: ref/sources/libdeflate/COPYING; ref/sources/libdeflate/Package.swift:20-51; ref/sources/ZIPFoundation/LICENSE;
ref/sources/ZIPFoundation/Package.swift:17-26; ref/SideStore/Dependencies/SideSign/Package.swift:15-25;
ref/SideStore/Dependencies/SideSign/Sources/Archiver/Archive.swift:1-7; ref/SideStore/Dependencies/minimuxer/LICENSE.

## 20. byStore Architecture Options

| Option                                                | Functional completeness                                                                              | Security and signing                                                                                                                                           | Maintenance / integration                                                                                                            | Assessment                                                                                                                       |
|-------------------------------------------------------|------------------------------------------------------------------------------------------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------------|--------------------------------------------------------------------------------------------------------------------------------------|----------------------------------------------------------------------------------------------------------------------------------|
| A. Reuse SideSign archive implementation              | Supports the common ZIP32 store/deflate IPA path; lacks ZIP64 and broader format handling            | Uncontained extraction, no quotas, whole-file buffers, metadata ambiguity and lossy symlink handling make it unsafe unchanged for untrusted input              | Lowest short-term integration cost because SideSign already supplies its façade; inherits the constraints and shared release cadence | **Reject unchanged**. Keep SideSign for signing/account functions, not as the untrusted archive boundary.                        |
| B. Use ZIPFoundation for general ZIP handling         | Supports store/deflate, ZIP64, streaming, directory and symlink APIs                                 | Better lexical path handling, but no resource quota, no root-descriptor protection, no IPA-specific validation or independent signed-output verification       | Already used by Minimuxer and pinned in the graph; MIT license and Swift API fit Apple targets                                       | **Best base**, behind a byStore policy layer and secure filesystem writer.                                                       |
| C. Dedicated native compression plus custom ZIP layer | Can tailor format, performance and constraints                                                       | Requires maintaining parser, writer, path policy, ZIP64, encoding, CRC, filesystem safety and extensive fuzzing; recreates the high-risk custom parser problem | High integration and audit burden; no demonstrated need for a new container implementation                                           | **Do not choose** absent measured gap and funded maintenance.                                                                    |
| D. Separate implementations by trust class            | Can reserve a narrow fast path for generated internal archives and a hardened path for untrusted IPA | Trust separation is useful, but only if each boundary has documented limits and the untrusted path is the default for user/network input                       | May be implemented as a single ZIPFoundation-based service with policy profiles, not two format stacks                               | **Recommended operating model**, using ZIPFoundation as the sole container engine and rejecting untrusted input at the boundary. |

ZIPFoundation is sufficient as the base engine for IPA operations only when byStore adds the IPA contract around it:
archive preflight, path/duplicate policy, bounded streaming, safe destination writes, app-bundle validation, explicit
mode/symlink policy, output reopen/verification and tests. It is not sufficient as a one-call replacement (unzipItem /
zipItem) for signing-sensitive, untrusted IPA handling.

The new independent byStore implementation does not need a direct libdeflate dependency for ZIP if it adopts
ZIPFoundation. libdeflate remains required transitively while the selected SideSign build uses it. Do not remove it from
SideSign's dependency graph as part of an archive-only design decision.

## 21. Recommended Minimal Archive API

Keep one small service and typed policy; do not expose raw path-writing to callers.

~~~swift
protocol AppArchiveService {
    func inspect(_ source: URL, policy: ArchivePolicy) throws -> ArchiveManifest
    func stageApp(from source: URL, into freshDirectory: URL,
                  policy: ArchivePolicy, progress: Progress?) throws -> StagedApp
    func rebuildIPA(from signedApp: StagedApp, to destination: URL,
                    policy: ArchivePolicy, progress: Progress?) throws -> VerifiedIPA
    func cleanup(_ staging: StagedApp) throws
}
~~~

ArchiveManifest should contain canonical entry paths, types, declared and observed sizes, compression method, CRC,
permissions and any rejected ambiguity. It should not treat CRC as a trust signal. ArchivePolicy should require:

1. A maximum compressed archive byte size, entry count, path byte length, per-entry expanded bytes, total expanded
   bytes, expansion ratio, nesting depth and operation time.
2. Methods 0 and 8 only; reject encryption, ZIP64 if the chosen implementation cannot validate it, malformed headers,
   mismatched central/local fields, overlapping data, truncation, duplicate names and unknown entry types.
3. Reject absolute paths, empty/dot/parent components, backslash, NUL, invalid encodings, Unicode/case collisions and
   names outside exactly one expected Payload/*.app tree.
4. Disallow symlinks by default for untrusted IPA input. If compatibility requires them, permit only validated relative
   targets and create/read through a root directory descriptor with O_NOFOLLOW semantics.
5. A fresh UUID staging root with exclusive, no-follow, root-relative file creation; never extract into shared app data
   or a user-picked existing tree.
6. Executable and directory-mode policy, timestamp policy, and explicit treatment of unsupported xattrs/ACLs/resource
   forks.
7. Output verification: reopen output with an independent parser, compare logical contents/modes to the signed tree, and
   verify signature/resource seals after reconstruction.
8. Cleanup of all staged files on every failure; destination replacement only after successful complete output
   verification.

inspect must reject before writes. stageApp must stream and enforce actual byte counts as data is produced. rebuildIPA
must preserve required IPA layout and metadata by explicit policy rather than blindly copy every source field.
VerifiedIPA must mean structural verification was performed; it must not imply Apple/device install acceptance.

## 22. Runtime and Security Validation Matrix

**Status for every row: NOT EXECUTED.** This audit did not build, test, fuzz, download, or run archive operations.

| Group / case                                        | Purpose and fixture                                                                                    | Expected result                                                                   | Component / environment                                | Status       |
|-----------------------------------------------------|--------------------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------|--------------------------------------------------------|--------------|
| Functional: valid IPA extract                       | Representative signed iOS IPA with one Payload app                                                     | One app staged; expected file tree and modes                                      | ZIPFoundation service; simulator and device filesystem | NOT EXECUTED |
| Functional: valid IPA rebuild                       | Signed bundle with app, extension and framework                                                        | Valid IPA, same logical signed tree, post-rebuild signature verification succeeds | byStore + CodeSignKit                                  | NOT EXECUTED |
| Functional: raw round trips                         | Fixed corpus and randomized data                                                                       | Byte-equal store/deflate round trips and expected CRC                             | SideSign, ZIPFoundation, libdeflate                    | NOT EXECUTED |
| Functional: stored / deflated entries               | One fixture for each method                                                                            | Both decoded exactly; other methods rejected                                      | Both libraries                                         | NOT EXECUTED |
| Functional: large archive                           | Many entries and large file within policy                                                              | Bounded memory/disk/time; accepted only below configured caps                     | iOS device and simulator                               | NOT EXECUTED |
| Functional: ZIP64                                   | ZIP64 size, offset, entry count, EOCD and descriptor fixtures                                          | ZIPFoundation accepts supported forms; SideSign rejects explicitly                | Both                                                   | NOT EXECUTED |
| Functional: Unicode names                           | UTF-8, CP437, normalization and invalid byte fixtures                                                  | Correct decode or deterministic rejection; no collisions                          | Apple filesystems                                      | NOT EXECUTED |
| Functional: executable permissions                  | 0755 main executable and nested tool                                                                   | Execute bit survives extraction, signing and rebuild                              | Device and simulator                                   | NOT EXECUTED |
| Functional: symlinks                                | Safe internal links and unsupported link forms                                                         | Default reject or exact documented safe preservation                              | APFS/iOS                                               | NOT EXECUTED |
| Functional: app extensions / frameworks             | IPA with nested .appex and .framework                                                                  | Tree structure preserved; all code targets signed and verified                    | CodeSignKit integration                                | NOT EXECUTED |
| Malformed: truncated headers / central directory    | Truncate every boundary in local, central and EOCD structures                                          | Reject with bounded work and no outside/partial output                            | Both parsers                                           | NOT EXECUTED |
| Malformed: CRC mismatch                             | Mutate CRC and content separately                                                                      | Reject before accepting output; cleanup partial file                              | Both                                                   | NOT EXECUTED |
| Malformed: unsupported compression / encryption     | Method outside 0/8 and encrypted flag                                                                  | Reject before extraction                                                          | Both                                                   | NOT EXECUTED |
| Malformed: invalid offsets / local-central mismatch | Point offsets outside file, into CD, to wrong header/name/method                                       | Reject; no bytes accepted from alternate region                                   | Both                                                   | NOT EXECUTED |
| Malformed: overlapping entries                      | Two central entries overlap data or point to same local header                                         | Reject duplicates/overlap before filesystem mutation                              | Both                                                   | NOT EXECUTED |
| Malformed: duplicate names / file-dir collision     | Duplicate exact path, case fold, Unicode normalized path, file vs directory                            | Reject preflight; no order-dependent output                                       | ZIPFoundation-backed service                           | NOT EXECUTED |
| Malformed: traversal and absolute paths             | ../, nested parent, leading slash, repeated separators, dot components, backslash and drive-like names | Reject before file creation                                                       | Both; test Foundation and POSIX behavior               | NOT EXECUTED |
| Malformed: symlink escape                           | Absolute link, ../ link, chain, pre-existing ancestor link, race replacement                           | Reject and prove no outside-root write                                            | ZIPFoundation + secure writer                          | NOT EXECUTED |
| Malformed: ZIP bomb / oversized declarations        | High ratio, declared output above limit, large entry count/name sizes                                  | Enforced caps stop before disk/memory exhaustion                                  | Both; device memory/disk budgets                       | NOT EXECUTED |
| Malformed: integer boundaries                       | UInt16/UInt32 maxima, ZIP64 > Int64.max, offset+size overflow values                                   | Deterministic error, never trap or wrap                                           | 64-bit Apple targets                                   | NOT EXECUTED |
| Lifecycle: cancellation                             | Cancel during long decompression and writing                                                           | Prompt stop; no published partial output                                          | Both and app service                                   | NOT EXECUTED |
| Lifecycle: disk full / interrupted writes           | Inject short write, permission failure and low disk space                                              | Typed error; output not promoted; staging cleaned                                 | Simulator/device with fault injection                  | NOT EXECUTED |
| Lifecycle: concurrent extraction                    | Same archive object and different archives to same/different destinations                              | Same object rejected/serialized; destinations isolated                            | Swift concurrency stress                               | NOT EXECUTED |
| Lifecycle: retries / partial cleanup                | Fail after N entries then retry                                                                        | Clean retry with no stale or overwritten data                                     | SideSign and ZIPFoundation callers                     | NOT EXECUTED |
| Lifecycle: process termination                      | Kill during staging and rebuild                                                                        | Recovery removes or quarantines orphan temp state                                 | Device                                                 | NOT EXECUTED |
| Integration: SideSign signing                       | Sign supported app bundle tree                                                                         | Signature covers final staged bytes and expected nested targets                   | SideSign + CodeSignKit                                 | NOT EXECUTED |
| Integration: resource sealing                       | Change file after signing and after packaging                                                          | Verification detects every post-sign mutation                                     | CodeSignKit verifier                                   | NOT EXECUTED |
| Integration: IPA installation                       | Install verified rebuilt IPA                                                                           | Transfer, device install terminal status and launch observed separately           | Physical iPhone                                        | NOT EXECUTED |
| Integration: profile-only refresh                   | Refresh profile without IPA extraction/signing                                                         | No ZIP or IPA path runs; profile result is reported accurately                    | App + Minimuxer                                        | NOT EXECUTED |
| Integration: backup / restore                       | SideSign backup ZIP with hostile and valid fixtures                                                    | Bounded import; no escape or stale partial restore                                | App sandbox                                            | NOT EXECUTED |
| Integration: real-device acceptance                 | Signing, pairing, refresh and installation on supported iOS versions                                   | Device outcome observed; build/ZIP success not substituted                        | Physical devices and valid user-entered credentials    | NOT EXECUTED |

## 23. Unresolved Questions and Adoption Gates

1. Do all supported Apple platforms normalize URL path components exactly as the source-level traversal analysis
   predicts? Verify with benign filesystem fixtures, then security tests in a disposable container.
2. Does every supported ZIPFoundation Compression framework version enforce the expected raw-DEFLATE end-of-stream and
   truncation semantics?
3. Can the app guarantee a fresh, exclusively owned staging directory and descriptor-relative no-follow extraction on
   every supported iOS version?
4. Which exact IPA files require preserved symlinks, extended attributes, flags or non-default permissions in the
   byStore target corpus?
5. What entry, per-file, total expansion, ratio, archive-size and time limits fit real App Store and sideloaded IPA
   distributions?
6. Which ZIP64 profiles and Unicode conventions are required by actual IPA feeds?
7. Can post-rebuild CodeSignKit verification accurately validate every nested bundle/resource and the final IPA
   contents?
8. What license/notice text applies to the pinned SideSign submodule, libdeflate fork modifications and all bundled
   native artifacts?
9. Which checks in the external unzipItem implementation are covered by fixtures in this exact ZIPFoundation revision,
   and do those tests pass on target Apple OS versions? No tests were executed here.
10. How will failures, cancellation, disk-full and process termination clean both temporary and promoted IPA files?

**Adoption gate:** byStore must not route untrusted IPA or ZIP inputs through SideSign's current extraction façade.
Before shipping, implement path containment and resource limits, strict parse validation, safe filesystem operations,
explicit signing/rebuild verification, then execute the matrix above on simulator and physical devices.

## 24. Source Reference Index

All line numbers below are from the exact revisions in section 3. Paths are relative to the byStore repository root.

| Ref | Pinned source and lines                                                                                                                                                                                                                                                                                                                                                                                                | Subject                                                                   |
|-----|------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------------|
| L01 | ref/sources/libdeflate/Package.swift:11-51                                                                                                                                                                                                                                                                                                                                                                             | C package, platforms, target and headers                                  |
| L02 | ref/sources/libdeflate/libdeflate.h:40-160                                                                                                                                                                                                                                                                                                                                                                             | Compressor API, levels, output bounds, thread-safety                      |
| L03 | ref/sources/libdeflate/libdeflate.h:169-323                                                                                                                                                                                                                                                                                                                                                                            | Decompressor ownership, result codes, output contract                     |
| L04 | ref/sources/libdeflate/CMakeLists.txt:40-56, 187-252                                                                                                                                                                                                                                                                                                                                                                   | Native build options and source families                                  |
| L05 | ref/sources/libdeflate/COPYING                                                                                                                                                                                                                                                                                                                                                                                         | License and copyright text                                                |
| L06 | ref/sources/libdeflate/libdeflate.h:325-360                                                                                                                                                                                                                                                                                                                                                                            | CRC-32 and Adler-32 public API                                            |
| Z01 | ref/sources/ZIPFoundation/Package.swift:1-26                                                                                                                                                                                                                                                                                                                                                                           | Swift modes, target dependencies and deployment floors                    |
| Z02 | ref/sources/ZIPFoundation/Sources/ZIPFoundation/Archive.swift:13-27, 56-108, 131-212                                                                                                                                                                                                                                                                                                                                   | Archive API, errors, mutable FILE backing, memory archive                 |
| Z03 | ref/sources/ZIPFoundation/Sources/ZIPFoundation/Archive.swift:218-255, 275-313                                                                                                                                                                                                                                                                                                                                         | Entry iteration and EOCD/ZIP64 scanning                                   |
| Z04 | ref/sources/ZIPFoundation/Sources/ZIPFoundation/Entry.swift:18-45, 47-110, 113-228                                                                                                                                                                                                                                                                                                                                     | Entry types, local/central metadata, encryption filter                    |
| Z05 | ref/sources/ZIPFoundation/Sources/ZIPFoundation/Entry+ZIP64.swift:25-63, 106-160                                                                                                                                                                                                                                                                                                                                       | ZIP64 fields and extra-field parser                                       |
| Z06 | ref/sources/ZIPFoundation/Sources/ZIPFoundation/Archive+ZIP64.swift:20-47, 77-92, 145-154                                                                                                                                                                                                                                                                                                                              | ZIP64 EOCD structure and field limits                                     |
| Z07 | ref/sources/ZIPFoundation/Sources/ZIPFoundation/Archive+Reading.swift:25-119                                                                                                                                                                                                                                                                                                                                           | Extraction, symlink policy and streaming API                              |
| Z08 | ref/sources/ZIPFoundation/Sources/ZIPFoundation/FileManager+ZIP.swift:17-82, 84-134                                                                                                                                                                                                                                                                                                                                    | zipItem/unzipItem orchestration                                           |
| Z09 | ref/sources/ZIPFoundation/Sources/ZIPFoundation/FileManager+ZIP.swift:138-190, 220-260, 351-372                                                                                                                                                                                                                                                                                                                        | Existence checks, attributes and lexical containment                      |
| Z10 | ref/sources/ZIPFoundation/Sources/ZIPFoundation/Data+Compression.swift:17-38, 50-93, 96-151, 163-260                                                                                                                                                                                                                                                                                                                   | Store/deflate methods, Apple Compression and zlib paths                   |
| Z11 | ref/sources/ZIPFoundation/Sources/ZIPFoundation/Data+Serialization.swift:31-92                                                                                                                                                                                                                                                                                                                                         | FILE reads, raw struct loads and short-read behavior                      |
| Z12 | ref/sources/ZIPFoundation/Sources/ZIPFoundation/Archive+Helpers.swift:17-43, 80-196                                                                                                                                                                                                                                                                                                                                    | Streamed read/write, limits and ZIP64 update logic                        |
| Z13 | ref/sources/ZIPFoundation/Sources/ZIPFoundation/Archive+Writing.swift:32-174, 183-262                                                                                                                                                                                                                                                                                                                                  | Add, cancellation rollback and archive replacement                        |
| Z14 | ref/sources/ZIPFoundation/Sources/CZLib/module.modulemap:11-15; ref/sources/ZIPFoundation/Sources/CZLib/shim.h:11-28                                                                                                                                                                                                                                                                                                   | zlib module                                                               |
| Z15 | ref/sources/ZIPFoundation/LICENSE                                                                                                                                                                                                                                                                                                                                                                                      | MIT license and copyright text                                            |
| Z16 | ref/sources/ZIPFoundation/Tests/ZIPFoundationTests/ZIPFoundationFileManagerTests.swift:145-163; ref/sources/ZIPFoundation/Tests/ZIPFoundationTests/ZIPFoundationProgressTests.swift:16-107, 183-215; ref/sources/ZIPFoundation/Tests/ZIPFoundationTests/ZIPFoundationReadingTests.swift:112-185, 215-248, 270-286; ref/sources/ZIPFoundation/Tests/ZIPFoundationTests/ZIPFoundationFileManagerTests+ZIP64.swift:33-103 | Existing test cases inspected but not executed                            |
| S01 | ref/SideStore/Dependencies/SideSign/Package.swift:5-57, 69-81                                                                                                                                                                                                                                                                                                                                                          | SideSign products, platform floors, libdeflate target                     |
| S02 | ref/SideStore/Dependencies/SideSign/Sources/Archiver/Archive.swift:24-147                                                                                                                                                                                                                                                                                                                                              | Entry and Reader API                                                      |
| S03 | ref/SideStore/Dependencies/SideSign/Sources/Archiver/Archive.swift:149-247                                                                                                                                                                                                                                                                                                                                             | Extraction, raw data, decompression and CRC                               |
| S04 | ref/SideStore/Dependencies/SideSign/Sources/Archiver/Archive.swift:250-333                                                                                                                                                                                                                                                                                                                                             | ZIP32 central-directory parser and permission application                 |
| S05 | ref/SideStore/Dependencies/SideSign/Sources/Archiver/Archive.swift:336-510                                                                                                                                                                                                                                                                                                                                             | ZIP32 writer and libdeflate compression                                   |
| S06 | ref/SideStore/Dependencies/SideSign/Sources/Archiver/Archive.swift:512-601                                                                                                                                                                                                                                                                                                                                             | EOCD finalization, close and errors                                       |
| S07 | ref/SideStore/Dependencies/SideSign/Sources/Archiver/FileManagerZip.swift:21-101                                                                                                                                                                                                                                                                                                                                       | Extraction path construction and app staging                              |
| S08 | ref/SideStore/Dependencies/SideSign/Sources/Archiver/FileManagerZip.swift:104-212                                                                                                                                                                                                                                                                                                                                      | ZIP creation, symlink resolution, overwrite and close                     |
| S09 | ref/SideStore/Dependencies/SideSign/Sources/CodeSigning/CodeSignerAPI.swift:63-80, 86-160, 211-220                                                                                                                                                                                                                                                                                                                     | Signer tree preparation and CodeSigner invocation                         |
| S10 | ref/SideStore/Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift:601-655, 658-678                                                                                                                                                                                                                                                                                                                        | Remote ODA ZIP, advisory hash mismatch and extraction                     |
| S11 | ref/SideStore/Dependencies/SideSign/CLI/CommandHandler.swift:90-165, 216-245, 274-284, 426-495                                                                                                                                                                                                                                                                                                                         | CLI archive callers and temp cleanup                                      |
| S12 | ref/SideStore/Dependencies/SideSign/Tests/SideSignTests/SideSignTests.swift:46-97                                                                                                                                                                                                                                                                                                                                      | Existing basic writer/reader tests (not run)                              |
| M01 | ref/SideStore/Dependencies/minimuxer/Package.swift:1-53                                                                                                                                                                                                                                                                                                                                                                | ZIPFoundation dependency and Minimuxer target                             |
| M02 | ref/SideStore/Dependencies/minimuxer/Package.resolved:13-20                                                                                                                                                                                                                                                                                                                                                            | Exact ZIPFoundation pin                                                   |
| M03 | ref/SideStore/Dependencies/minimuxer/Sources/Services/Mounter.swift:89-155, 158-172                                                                                                                                                                                                                                                                                                                                    | DDI ZIP download/extraction and cleanup                                   |
| M04 | ref/SideStore/Dependencies/minimuxer/Sources/MinimuxerImpl.swift:483-504                                                                                                                                                                                                                                                                                                                                               | Profile dump ZIP creation and cleanup                                     |
| A01 | ref/SideStore/SideStore/Core/Operations/StandaloneOperations/DownloadAppOperation.swift:182-223                                                                                                                                                                                                                                                                                                                        | IPA extraction and source-temp cleanup                                    |
| A02 | ref/SideStore/SideStore/Core/Operations/PipelineOperations/ResignAppOperation.swift:24-53, 57-80                                                                                                                                                                                                                                                                                                                       | App-tree staging before signing                                           |
| A03 | ref/SideStore/SideStore/Core/Operations/PipelineOperations/CreateIpaOperation.swift:12-42                                                                                                                                                                                                                                                                                                                              | Optional IPA rebuild                                                      |
| A04 | ref/SideStore/SideStore/Core/Operations/PipelineExecutor.swift:142-174                                                                                                                                                                                                                                                                                                                                                 | Sign, create and send pipeline dispatch                                   |
| A05 | ref/SideStore/SideStore/Core/Operations/PipelineOperations/SendAppOperation.swift:25-49                                                                                                                                                                                                                                                                                                                                | IPA vs directory transfer                                                 |
| A06 | ref/SideStore/AltStore/Managing Apps/AppManager.swift:488-520                                                                                                                                                                                                                                                                                                                                                          | IPA Info.plist lookup using whole-entry Reader                            |
| A07 | ref/SideStore/SideStore/Utils/common/ArchiveFingerprint.swift:13-53, 96-112                                                                                                                                                                                                                                                                                                                                            | Metadata fingerprint and file-hash fallback                               |
| A08 | ref/SideStore/SideStore/Utils/importexport/ImportExport.swift:161-196                                                                                                                                                                                                                                                                                                                                                  | User-selected backup ZIP import                                           |
| A09 | ref/SideStore/SideStore/Core/Operations/PipelineOperations/StageBackupAppOperation.swift:43-60                                                                                                                                                                                                                                                                                                                         | SideBackup IPA extraction                                                 |
| A10 | ref/SideStore/SideStore/Views/Components/BundleResourceBrowserView.swift:329-340                                                                                                                                                                                                                                                                                                                                       | Bundle browser extraction                                                 |
| A11 | ref/SideStore/AltStore/My Apps/MyAppsViewController.swift:1640-1650                                                                                                                                                                                                                                                                                                                                                    | Backup ZIP creation                                                       |
| A12 | ref/SideStore/SideStore/Core/Operations/PipelineOperations/ResignAppOperation.swift:190-202                                                                                                                                                                                                                                                                                                                            | SideStore signing call without AltSideStore's profile authorization guard |
| A13 | ref/SideStore/SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift:13-67                                                                                                                                                                                                                                                                                                                             | SideStore profile-only refresh path                                       |
| D01 | docs/ref/SIDESIGN.md:17-19, 42-62, 680-760                                                                                                                                                                                                                                                                                                                                                                             | Prior static archive and signing findings                                 |
| D02 | docs/ref/MINIMUXER.md:750-775, 970-995                                                                                                                                                                                                                                                                                                                                                                                 | Prior ZIPFoundation integration notes                                     |
| D03 | docs/ref/CODESIGNKIT.md:55-60, 220-245                                                                                                                                                                                                                                                                                                                                                                                 | CodeSignKit bundle-signing boundary                                       |
| T01 | ref/AltSideStore/Dependencies/SideSign/Sources/Archiver/Archive.swift:24-601                                                                                                                                                                                                                                                                                                                                           | AltSideStore copy of the custom ZIP32 parser/writer                       |
| T02 | ref/AltSideStore/Dependencies/SideSign/Sources/Archiver/FileManagerZip.swift:21-212                                                                                                                                                                                                                                                                                                                                    | AltSideStore extraction and archive creation façade                       |
| T03 | ref/AltSideStore/SideStore/Core/Operations/StandaloneOperations/DownloadAppOperation.swift:182-223                                                                                                                                                                                                                                                                                                                     | AltSideStore IPA extraction call site                                     |
| T04 | ref/AltSideStore/SideStore/Core/Operations/PipelineOperations/ResignAppOperation.swift:193-209                                                                                                                                                                                                                                                                                                                         | AltSideStore profile/certificate guard before signing                     |
| T05 | ref/AltSideStore/SideStore/Core/Operations/PipelineOperations/CreateIpaOperation.swift:12-42                                                                                                                                                                                                                                                                                                                           | AltSideStore optional IPA reconstruction call site                        |
| T06 | ref/AltSideStore/SideStore/Core/Operations/PipelineExecutor.swift:142-174                                                                                                                                                                                                                                                                                                                                              | AltSideStore pipeline dispatch                                            |
| T07 | ref/AltSideStore/SideStore/Core/Operations/PipelineOperations/SendAppOperation.swift:25-49                                                                                                                                                                                                                                                                                                                             | AltSideStore transfer selection                                           |
| T08 | ref/AltSideStore/AltStore/Managing Apps/AppManager.swift:488-520                                                                                                                                                                                                                                                                                                                                                       | AltSideStore IPA metadata lookup                                          |
| T09 | ref/AltSideStore/SideStore/Utils/common/ArchiveFingerprint.swift:13-53, 96-112                                                                                                                                                                                                                                                                                                                                         | AltSideStore archive fingerprint                                          |
| T10 | ref/AltSideStore/SideStore/Utils/importexport/ImportExport.swift:161-196                                                                                                                                                                                                                                                                                                                                               | AltSideStore backup ZIP import                                            |
| T11 | ref/AltSideStore/SideStore/Core/Operations/PipelineOperations/StageBackupAppOperation.swift:43-60                                                                                                                                                                                                                                                                                                                      | AltSideStore SideBackup staging                                           |
| T12 | ref/AltSideStore/SideStore/Views/Components/BundleResourceBrowserView.swift:329-340                                                                                                                                                                                                                                                                                                                                    | AltSideStore bundle resource extraction                                   |
| T13 | ref/AltSideStore/AltStore/My Apps/MyAppsViewController.swift:1640-1650                                                                                                                                                                                                                                                                                                                                                 | AltSideStore backup ZIP creation                                          |
| T14 | ref/AltSideStore/SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift:13-67                                                                                                                                                                                                                                                                                                                          | AltSideStore profile-only refresh path                                    |

Targeted consumer-search scope: tracked Swift source below SideStore, AltStore, SideBackup and Dependencies in each
pinned app tree; searched ZIPFoundation imports and calls to unzipItem, zipItem, unzipArchive, unzipAppBundle,
zipAppBundle, zipDirectory, Archive.Reader and Archive.Writer. Not found means not found in that search scope, not
inside opaque native binaries or dynamically supplied code.

## 25. Final Verdict

The archive audit is complete as a static source and integration reference at the six exact pins. It is linked from
docs/REF.md. SideSign is the actual app IPA archive path and must not be trusted as a safe extractor for untrusted input
in its current form. ZIPFoundation is the better base for byStore's ZIP container operations, but it still requires
policy, limits, root-confined extraction and post-sign output verification. libdeflate is a raw compression/checksum
primitive and not a competing ZIP manager.

No runtime/security validation was performed. The principal release gate is to close the SideSign untrusted-path
exposure in byStore's chosen archive service, then execute the path, size, malformed-input, signing/rebuild, cleanup and
real-device tests in section 22. A further static audit is not required to establish the source-level architecture;
implementation changes will need focused review and runtime validation.
