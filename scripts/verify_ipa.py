#!/usr/bin/env python3
"""Read-only iOS product inspection against an independently reviewed manifest.

Run with a candidate (.ipa, .app or .appex), its version-1 JSON manifest, an
independent receipt directory, and a private scratch parent.

Manifest paths are relative to Payload, including that component. Use exact
file SHA-256 values, and bundle records with identifier, executable, minimum_os
(normalized as major.minor.patch or null), and profile_sha256 (or null).
Signed variants also carry signature records keyed by bundle or dylib path,
with identifier, team, certificate_sha256 and entitlements_sha256. The
entitlement digest uses a binary plist with sorted keys. For an IPA, hash the
whole archive. For a loose product, hash the sorted directory list and file
size, bytes and executable-bit inventory with product_tree_v1_sha256.

Each linkage, sources and notices receipt declares artifact_sha256. The linkage
receipt also declares linkage_sha256, the sources receipt declares revision and
inputs_sha256, and the notices receipt declares a resources path-to-hash map.
The manifest binds each receipt by filename and SHA-256.
"""
from __future__ import annotations

import argparse
from contextlib import nullcontext
from dataclasses import dataclass
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import selectors
import stat
import struct
import subprocess
import sys
import tempfile
import time
import unicodedata
from xml.parsers.expat import ExpatError
import zipfile
import zlib


CHUNK = 64 * 1024
MIB = 1024 * 1024
MAX_ARCHIVE = 512 * MIB
MAX_EXPANDED = 1024 * MIB
MAX_MEMBER = 256 * MIB
MAX_METADATA = 1 * MIB
MAX_MANIFEST = 8 * MIB
MAX_ENTRIES = 20_000
MAX_SLICES = 8
MAX_COMMANDS = 4096
MAX_SECONDS = 180
MAX_TOOL_SECONDS = 15
HEX = re.compile(r"[a-f0-9]{64}\Z")
IDENTIFIER = re.compile(r"[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)+\Z")
MODE = frozenset({"unsigned", "ad-hoc", "apple"})
PLATFORM = {2: "ios", 7: "ios-simulator"}
BUNDLE_TYPES = {".app": "APPL", ".appex": "XPC!", ".framework": "FMWK"}
DYLIB_COMMANDS = {
    0xC: "load", 0x80000018: "weak", 0x8000001F: "reexport",
    0x80000023: "upward", 0x20: "lazy", 0xD: "id",
}
MACH_64 = {b"\xcf\xfa\xed\xfe": "<", b"\xfe\xed\xfa\xcf": ">"}
FAT = {
    b"\xca\xfe\xba\xbe": (">", "iiIII"), b"\xca\xfe\xba\xbf": (">", "iiQQII"),
    b"\xbe\xba\xfe\xca": ("<", "iiIII"), b"\xbf\xba\xfe\xca": ("<", "iiQQII"),
}
OTHER_MACH = frozenset({b"\xce\xfa\xed\xfe", b"\xfe\xed\xfa\xce"})
PROTECTED_SUFFIXES = frozenset({
    ".p12", ".pfx", ".p8", ".pkcs12", ".pkcs8", ".key", ".keychain", ".keychain-db", ".pairing", ".bstx",
    ".mobiledevicepairing", ".xctest", ".xctestrun", ".xctestplan", ".xcresult",
})
PROTECTED_NAMES = frozenset({
    "adi", "adi.pb", "libadi.so", "libstoreservicescore.so", "id_rsa", "id_ed25519",
    ".env", "pairingrecord.plist", "fixture-credentials.json",
})
# Check markers across read boundaries. Only test presence and never emit content.
PROTECTED_MARKERS = tuple(
    b"-----BEGIN " + label + b"-----"
    for label in (b"PRIVATE KEY", b"RSA PRIVATE KEY", b"EC PRIVATE KEY",
                  b"ENCRYPTED PRIVATE KEY", b"OPENSSH PRIVATE KEY")
) + (b"<key>HostPrivateKey</key>", b"<key>RootPrivateKey</key>")
PKCS12_CONTENT_OIDS = frozenset(bytes.fromhex(value) for value in ("2a864886f70d010701", "2a864886f70d010702"))
PKCS12_KEY_BAG_OIDS = frozenset(bytes.fromhex(value) for value in ("2a864886f70d010c0a0101", "2a864886f70d010c0a0102"))
PKCS8_PASSWORD_ENCRYPTION_OIDS = frozenset(
    bytes.fromhex("2a864886f70d0105") + bytes((value,)) for value in (1, 3, 4, 6, 10, 11, 13)
) | frozenset(bytes.fromhex("2a864886f70d010c01") + bytes((value,)) for value in range(1, 7))


class Rejected(Exception):
    def __init__(self, code: str, *, unsupported: bool = False):
        super().__init__(code)
        self.code = code
        self.unsupported = unsupported


def require(condition, code: str) -> None:
    if not condition:
        raise Rejected(code)


def unsupported(code: str):
    raise Rejected(code, unsupported=True)


def canonical_digest(value) -> str:
    payload = json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"), allow_nan=False)
    return hashlib.sha256(payload.encode()).hexdigest()


def tick(deadline: float) -> None:
    require(time.monotonic() < deadline, "inspection_deadline")


def stamp(info: os.stat_result):
    return info.st_dev, info.st_ino, info.st_mode, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def open_regular(path, *, dir_fd=None):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dir_fd)
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        os.close(fd)
        raise Rejected("unsafe_file_type")
    return os.fdopen(fd, "rb")


def bounded_file(path: Path, limit: int) -> bytes:
    with open_regular(path) as source:
        before = os.fstat(source.fileno())
        require(before.st_size <= limit, "metadata_limit")
        data = source.read(limit + 1)
        require(len(data) <= limit, "metadata_limit")
        require(stamp(os.fstat(source.fileno())) == stamp(before), "input_changed")
        return data


def parse_plist(data: bytes, code: str):
    require(len(data) <= MAX_METADATA, "metadata_limit")
    try:
        return plistlib.loads(data)
    except (ValueError, TypeError, OverflowError, RecursionError, struct.error,
            plistlib.InvalidFileException, ExpatError, IndexError, KeyError) as error:
        raise Rejected(code) from error


def properties(data: bytes, code: str) -> dict:
    value = parse_plist(data, code)
    require(isinstance(value, dict), code)
    return value


def reject_pairing_plist(path: Path) -> None:
    data = bounded_file(path, MAX_METADATA)
    if not data.startswith(b"bplist00"):
        return
    pending = [parse_plist(data, "invalid_resource_plist")]
    seen = set()
    while pending:
        value = pending.pop()
        if not isinstance(value, (dict, list)) or id(value) in seen:
            continue
        seen.add(id(value))
        require(len(seen) <= MAX_ENTRIES, "metadata_limit")
        if isinstance(value, dict):
            require(not ({"HostPrivateKey", "RootPrivateKey"} & value.keys()), "protected_material")
            pending.extend(value.values())
        else:
            pending.extend(value)


def json_object(data: bytes, code: str) -> dict:
    def unique(pairs):
        result = dict(pairs)
        require(len(pairs) == len(result), code)
        return result

    try:
        value = json.loads(data, object_pairs_hook=unique)
    except (ValueError, RecursionError) as error:
        raise Rejected(code) from error
    require(isinstance(value, dict), code)
    return value


def safe_parts(value: str) -> tuple[str, ...]:
    require(isinstance(value, str) and value, "unsafe_path")
    require(not any(c in value for c in ("\\", ":")), "unsafe_path")
    require(all(unicodedata.category(c) not in {"Cc", "Cf", "Cs"} for c in value), "unsafe_path")
    parts = tuple(value.split("/"))
    require(len(value.encode()) <= 1024 and len(parts) <= 24, "path_limit")
    require(all(p not in ("", ".", "..") and not p.endswith((".", " ")) and len(p.encode()) <= 255
                for p in parts), "unsafe_path")
    return parts


def protected_path(parts: tuple[str, ...]) -> None:
    for part in parts:
        name = part.casefold()
        if Path(name).suffix in PROTECTED_SUFFIXES or name in PROTECTED_NAMES or name.startswith(".env."):
            raise Rejected("protected_material")


def der_field(data: bytes, offset: int, limit: int) -> tuple[int, int, int]:
    """Read one bounded DER header. The payload need not fit in the sampled prefix."""
    if offset + 2 > min(len(data), limit):
        raise ValueError
    tag, count = data[offset:offset + 2]
    start = offset + 2
    if count >= 128:
        width = count - 128
        if not 1 <= width <= 4 or start + width > min(len(data), limit) or data[start] == 0:
            raise ValueError
        count = int.from_bytes(data[start:start + width], "big")
        if count < 128:
            raise ValueError
        start += width
    end = start + count
    if end > limit:
        raise ValueError
    return tag, start, end


def protected_container(prefix: bytes, size: int) -> bool:
    # BSTX v1 is a protected transfer. Identify its header/length without examining the payload.
    if prefix.startswith(b"BSTX\x00\x01") and len(prefix) >= 47:
        length = int.from_bytes(prefix[39:47], "big")
        return prefix[6] in (1, 2, 3, 4) and size == 47 + length + 16
    if not prefix.startswith(b"\x30"):
        return False
    try:
        _, start, root = der_field(prefix, 0, size)
        if root != size:
            return False
        first, a, b = der_field(prefix, start, root)
        second, c, d = der_field(prefix, b, root)
        if first == 0x06 and second == 0xA0:
            # A detached keyBag or pkcs8ShroudedKeyBag (RFC 7292).
            return prefix[a:b] in PKCS12_KEY_BAG_OIDS
        if first == 0x30 and second == 0x04 and d == root:
            # A password-encrypted EncryptedPrivateKeyInfo. A DigestInfo has the
            # same shape, so distinguish it by the password-encryption algorithm.
            tag, x, y = der_field(prefix, a, b)
            return tag == 0x06 and prefix[x:y] in PKCS8_PASSWORD_ENCRYPTION_OIDS and d > c
        if first != 0x02 or b - a != 1:
            return False
        version = prefix[a]
        if version == 3 and second == 0x30:
            # PKCS#12 PFX v3. Catch protected and legacy containers alike.
            tag, x, y = der_field(prefix, c, d)
            content, _, _ = der_field(prefix, y, d)
            return tag == 0x06 and prefix[x:y] in PKCS12_CONTENT_OIDS and content == 0xA0
        if version in (0, 1) and second == 0x30:
            # PKCS#8 PrivateKeyInfo / OneAsymmetricKey (RFC 5958).
            algorithm, _, _ = der_field(prefix, c, d)
            key, x, y = der_field(prefix, d, root)
            return algorithm == 0x06 and key == 0x04 and y > x
        if version == 1 and second == 0x04:
            # SEC 1 ECPrivateKey (RFC 5915) starts with v1 and the private octets.
            return 1 <= d - c <= 128 and (d == root or prefix[d:d + 1] in (b"\xa0", b"\xa1"))
        if version in (0, 1) and second == 0x02:
            # PKCS#1 RSAPrivateKey (RFC 8017) has nine INTEGERs before optional other primes.
            for _ in range(7):
                tag, x, d = der_field(prefix, d, root)
                if tag != 0x02 or d == x:
                    return False
            return d == root if version == 0 else prefix[d:d + 1] == b"\x30"
    except (ValueError, IndexError):
        pass
    return False


@dataclass(frozen=True)
class File:
    sha256: str
    size: int
    executable: bool
    magic: bytes


class Product:
    def __init__(self, stage: Path, root: str, deadline: float):
        self.stage = stage
        self.root = root
        self.deadline = deadline
        self.names: dict[str, tuple[str, bool]] = {}
        self.directories: set[str] = set()
        self.files: dict[str, File] = {}
        self.total_bytes = 0

    def admit(self, parts: tuple[str, ...], directory: bool) -> None:
        protected_path(parts)
        if parts[0] != "Payload":
            unsupported("archive_layout_unsupported")
        require(len(parts) == 1 or parts[1] == self.root, "unexpected_product_root")
        require(directory or len(parts) >= 3, "unexpected_product_root")
        for index in range(1, len(parts) + 1):
            name = "/".join(parts[:index])
            child_is_dir = index < len(parts) or directory
            key = unicodedata.normalize("NFC", name.casefold())
            existing = self.names.get(key)
            require(existing is None or existing == (name, child_is_dir), "path_collision")
            self.names[key] = (name, child_is_dir)
            require(len(self.names) <= MAX_ENTRIES, "entry_limit")
            if child_is_dir:
                self.directories.add(name)

    def store(self, name: str, source, expected_size: int, executable: bool) -> None:
        require(name not in self.files, "duplicate_path")
        require(0 <= expected_size <= MAX_MEMBER, "member_limit")
        require(self.total_bytes + expected_size <= MAX_EXPANDED, "expanded_limit")
        path = self.stage / name
        path.parent.mkdir(parents=True, exist_ok=True)
        digest = hashlib.sha256()
        size = 0
        lead = tail = b""
        keep = max(map(len, PROTECTED_MARKERS)) - 1
        with path.open("xb") as target:
            while True:
                tick(self.deadline)
                block = source.read(CHUNK)
                if not block:
                    break
                size += len(block)
                require(size <= expected_size, "member_size_mismatch")
                window = tail + block
                require(not any(marker in window for marker in PROTECTED_MARKERS), "protected_material")
                tail = window[-keep:]
                if len(lead) < CHUNK:
                    lead += block[:CHUNK - len(lead)]
                digest.update(block)
                target.write(block)
        require(size == expected_size, "member_size_mismatch")
        require(not protected_container(lead, size), "protected_material")
        if executable:
            path.chmod(0o700)
        self.total_bytes += size
        self.files[name] = File(digest.hexdigest(), size, executable, lead[:4])

    def tree_digest(self) -> str:
        return canonical_digest({
            "directories": sorted(self.directories),
            "files": {
                p: {"sha256": f.sha256, "size": f.size, "executable": f.executable}
                for p, f in self.files.items()
            },
        })

    def read_directory(self, candidate: Path) -> str:
        def walk(directory_fd: int, prefix: tuple[str, ...]) -> None:
            before = os.fstat(directory_fd)
            with os.scandir(directory_fd) as entries:
                for entry in entries:
                    tick(self.deadline)
                    parts = safe_parts("/".join((*prefix, entry.name)))
                    info = entry.stat(follow_symlinks=False)
                    directory = stat.S_ISDIR(info.st_mode)
                    require(directory or (stat.S_ISREG(info.st_mode) and info.st_nlink == 1), "unsafe_file_type")
                    self.admit(parts, directory)
                    if directory:
                        fd = os.open(entry.name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=directory_fd)
                        try:
                            require(stamp(os.fstat(fd)) == stamp(info), "input_changed")
                            walk(fd, parts)
                        finally:
                            os.close(fd)
                        continue
                    with open_regular(entry.name, dir_fd=directory_fd) as source:
                        require(stamp(os.fstat(source.fileno())) == stamp(info), "input_changed")
                        self.store("/".join(parts), source, info.st_size, bool(info.st_mode & 0o111))
                        require(stamp(os.fstat(source.fileno())) == stamp(info), "input_changed")
            require(stamp(os.fstat(directory_fd)) == stamp(before), "input_changed")

        self.admit(("Payload", self.root), True)
        fd = os.open(candidate, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            before = os.fstat(fd)
            walk(fd, ("Payload", self.root))
            require(stamp(candidate.lstat()) == stamp(before), "input_changed")
        finally:
            os.close(fd)
        return self.tree_digest()

    def read_ipa(self, candidate: Path) -> str:
        with open_regular(candidate) as source:
            before = os.fstat(source.fileno())
            require(22 <= before.st_size <= MAX_ARCHIVE, "archive_size")
            count = zip_directory(source, before.st_size)
            source.seek(0)
            digest = hashlib.sha256()
            while block := source.read(CHUNK):
                tick(self.deadline)
                digest.update(block)
                require(source.tell() <= before.st_size, "input_changed")

            with zipfile.ZipFile(source) as archive:
                infos = archive.infolist()
                require(len(infos) == count, "archive_directory_mismatch")
                checked = {}
                directories = set()
                for info in infos:
                    tick(self.deadline)
                    path = info.orig_filename
                    is_dir = path.endswith("/")
                    parts = safe_parts(path[:-1] if is_dir else path)
                    name = "/".join(parts)
                    require(name not in checked and name not in directories, "duplicate_path")
                    self.admit(parts, is_dir)
                    if info.flag_bits & (1 | 64 | 8192):
                        unsupported("archive_encryption_unsupported")
                    if info.compress_type not in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED):
                        unsupported("archive_compression_unsupported")
                    mode = info.external_attr >> 16
                    expected_type = stat.S_IFDIR if is_dir else stat.S_IFREG
                    require(stat.S_IFMT(mode) in (0, expected_type), "unsafe_file_type")
                    require(not is_dir or info.file_size == 0, "archive_directory_mismatch")
                    if is_dir:
                        directories.add(name)
                    else:
                        checked[name] = info, bool(mode & 0o111)
                require(sum(info.file_size for info, _ in checked.values()) <= MAX_EXPANDED, "expanded_limit")
                for name, (info, executable) in sorted(checked.items()):
                    require(info.file_size <= MAX_MEMBER, "member_limit")
                    with archive.open(info) as member:
                        self.store(name, member, info.file_size, executable)
                # Read directory local headers as well. A valid directory has no payload.
                for info in infos:
                    if info.is_dir():
                        with archive.open(info) as directory:
                            require(not directory.read(1), "archive_directory_mismatch")
            require(stamp(os.fstat(source.fileno())) == stamp(before), "input_changed")
            require(stamp(candidate.lstat()) == stamp(before), "input_changed")
        return digest.hexdigest()


def zip_directory(source, size: int) -> int:
    # Bound central-directory work before zipfile constructs its in-memory inventory.
    tail_size = min(size, 65535 + 22)
    source.seek(size - tail_size)
    tail = source.read(tail_size)
    require(len(tail) == tail_size, "input_changed")
    end = tail.rfind(b"PK\x05\x06")
    require(end >= 0 and len(tail) - end >= 22, "invalid_archive")
    _, disk, central_disk, local_count, count, length, offset, comment = struct.unpack_from("<4s4H2LH", tail, end)
    require(end + 22 + comment == len(tail), "invalid_archive")
    if disk or central_disk or local_count != count:
        unsupported("archive_multivolume_unsupported")
    if count == 0xFFFF or length == 0xFFFFFFFF or offset == 0xFFFFFFFF:
        unsupported("archive_zip64_unsupported")
    require(0 < count <= MAX_ENTRIES and length <= MAX_MANIFEST, "archive_directory_limit")
    central_end = size - len(tail) + end
    require(offset + length == central_end, "invalid_archive")
    position = offset
    for _ in range(count):
        central = read_at(source, position, 46, central_end)
        require(central[:4] == b"PK\x01\x02", "invalid_archive")
        name, extra, comment_size = struct.unpack_from("<3H", central, 28)
        position += 46 + name + extra + comment_size
        require(position <= central_end, "invalid_archive")
    require(position == central_end, "archive_directory_mismatch")
    source.seek(0)
    require(source.read(4) == b"PK\x03\x04", "invalid_archive")
    return count


def read_at(source, offset: int, length: int, limit: int) -> bytes:
    require(0 <= offset <= limit and 0 <= length <= limit - offset, "macho_range")
    source.seek(offset)
    data = source.read(length)
    require(len(data) == length, "macho_range")
    return data


def version_from_number(version: int) -> tuple[int, int, int]:
    return version >> 16, (version >> 8) & 255, version & 255


def version_string(version: tuple[int, int, int]) -> str:
    return ".".join(map(str, version))


def parse_version(value, code: str) -> tuple[int, int, int]:
    require(isinstance(value, str) and re.fullmatch(r"[0-9]{1,5}(?:\.[0-9]{1,3}){0,2}", value), code)
    numbers = [int(x) for x in value.split(".")]
    numbers += [0] * (3 - len(numbers))
    require(numbers[0] > 0 and all(n <= 255 for n in numbers[1:]), code)
    return tuple(numbers)


def arch_name(cpu: int, subtype: int) -> str:
    base = subtype & 0xFFFFFF
    if cpu == 0x100000C and base in (0, 1, 2):
        return "arm64e" if base == 2 else "arm64"
    if cpu == 0x1000007 and base in (3, 8):
        return "x86_64h" if base == 8 else "x86_64"
    unsupported("macho_architecture_unsupported")


def load_string(command: bytes, endian: str, minimum: int) -> str:
    require(len(command) >= minimum, "macho_load_command")
    start = struct.unpack_from(endian + "I", command, 8)[0]
    require(minimum <= start < len(command), "macho_load_command")
    end = command.find(b"\0", start)
    require(end > start and end - start <= 1024, "macho_load_command")
    try:
        text = command[start:end].decode()
    except UnicodeError as error:
        raise Rejected("macho_load_command") from error
    prefixes = ("/usr/lib/", "/System/Library/", "@rpath/", "@loader_path", "@executable_path")
    require(text.startswith(prefixes) and not re.search(r"[\x00-\x1f\x7f\\]", text), "unexpected_link_path")
    require(not text.startswith(("@loader_path", "@executable_path"))
            or text.split("/", 1)[0] in ("@loader_path", "@executable_path"), "unexpected_link_path")
    return text


def macho_slice(source, start, size, outer_cpu=None) -> dict:
    end = start + size
    header = read_at(source, start, 32, end)
    if header[:4] not in MACH_64:
        unsupported("macho_format_unsupported")
    endian = MACH_64[header[:4]]
    cpu, subtype, kind, count, length, _, _ = struct.unpack_from(endian + "ii5I", header, 4)
    require(outer_cpu is None or (cpu, subtype) == outer_cpu, "macho_slice_mismatch")
    arch = arch_name(cpu, subtype)
    if kind not in (2, 6):
        unsupported("macho_file_type_unsupported")
    require(0 < count <= MAX_COMMANDS and count * 8 <= length <= MAX_METADATA, "macho_load_command_limit")
    table = read_at(source, start + 32, length, end)
    cursor = 0
    build = []
    links, rpaths = [], []
    signature = False
    for _ in range(count):
        require(cursor + 8 <= length, "macho_load_command")
        tag, span = struct.unpack_from(endian + "II", table, cursor)
        require(span >= 8 and span % 8 == 0 and span <= length - cursor, "macho_load_command")
        command = table[cursor:cursor + span]
        cursor += span
        if tag == 0x32:
            require(span >= 24, "macho_load_command")
            platform, minimum, sdk, ntools = struct.unpack_from(endian + "IIII", command, 8)
            require(span == 24 + ntools * 8, "macho_load_command")
            build.append((PLATFORM.get(platform), minimum, sdk))
        elif tag in (0x24, 0x25, 0x2F, 0x30):
            require(span == 16, "macho_load_command")
            minimum, sdk = struct.unpack_from(endian + "II", command, 8)
            platform = ("ios-simulator" if arch.startswith("x86_64") else "ios") if tag == 0x25 else None
            build.append((platform, minimum, sdk))
        elif tag in (0x21, 0x2C):
            require(span >= 20, "macho_load_command")
            if struct.unpack_from(endian + "I", command, 16)[0]:
                unsupported("encrypted_macho_unsupported")
        elif tag == 0x1D:
            require(not signature and span == 16, "macho_signature_layout")
            offset, length_ = struct.unpack_from(endian + "II", command, 8)
            require(32 + length <= offset <= size and 0 < length_ <= min(size - offset, 8 * MIB), "macho_signature_layout")
            signature = True
        elif tag in DYLIB_COMMANDS:
            links.append({"kind": DYLIB_COMMANDS[tag], "path": load_string(command, endian, 24)})
        elif tag == 0x8000001C:
            rpaths.append(load_string(command, endian, 12))
    require(cursor == length and len(build) == 1, "macho_build_version")
    platform, minimum, sdk = build[0]
    if platform is None:
        unsupported("macho_platform_unsupported")
    require(minimum >= 0x10000 and (sdk == 0 or sdk >= minimum), "macho_build_version")
    return {"architecture": arch, "platform": platform, "kind": "execute" if kind == 2 else "dylib",
            "minimum_os": version_string(version_from_number(minimum)),
            "sdk": version_string(version_from_number(sdk)), "links": links, "rpaths": rpaths,
            "signature_command": signature}


def macho(path: Path, file: File) -> list:
    with path.open("rb") as source:
        if file.magic in FAT:
            endian, layout = FAT[file.magic]
            count = struct.unpack(endian + "I", read_at(source, 4, 4, file.size))[0]
            require(1 <= count <= MAX_SLICES, "macho_slice_limit")
            width = struct.calcsize(endian + layout)
            header_end = 8 + count * width
            table = read_at(source, 8, count * width, file.size)
            spans = []
            for slot in struct.iter_unpack(endian + layout, table):
                cpu, subtype, offset, length, align, *reserved = slot
                require(not any(reserved) and align <= 30, "macho_slice_layout")
                require(header_end <= offset <= file.size and offset % (1 << align) == 0
                        and 32 <= length <= file.size - offset, "macho_slice_layout")
                spans.append((offset, length, cpu, subtype))
            previous_end = header_end
            for offset, length, _, _ in sorted(spans):
                require(offset >= previous_end, "macho_slice_overlap")
                previous_end = offset + length
            slices = [macho_slice(source, offset, length, (cpu, subtype)) for offset, length, cpu, subtype in spans]
        else:
            slices = [macho_slice(source, 0, file.size)]
    require(len({s["architecture"] for s in slices}) == len(slices)
            and len({s["kind"] for s in slices}) == 1, "macho_slice_mismatch")
    return sorted(slices, key=lambda row: row["architecture"])


def bundle_layout(product: Product, code: dict, ceiling: tuple) -> dict:
    root = f"Payload/{product.root}"
    bundles = {}
    executables = set()
    for name in sorted(product.directories):
        if not name.startswith(root):
            continue
        path = Path(name)
        suffix = path.suffix
        if suffix not in BUNDLE_TYPES:
            continue
        if name != root:
            is_extension = suffix == ".appex" and path.parent == Path(root) / "PlugIns" and product.root.endswith(".app")
            is_framework = suffix == ".framework" and str(path.parent.parent) in bundles and path.parent.name == "Frameworks"
            if not (is_extension or is_framework):
                unsupported("nested_bundle_unsupported")
        info_path = name + "/Info.plist"
        require(info_path in product.files, "missing_bundle_info")
        info = properties(bounded_file(product.stage / info_path, MAX_METADATA), "invalid_bundle_info")
        identifier = info.get("CFBundleIdentifier")
        executable = info.get("CFBundleExecutable")
        require(isinstance(identifier, str) and len(identifier) <= 255 and IDENTIFIER.fullmatch(identifier), "invalid_bundle_info")
        require(isinstance(executable, str) and len(safe_parts(executable)) == 1, "invalid_bundle_info")
        require(info.get("CFBundlePackageType") == BUNDLE_TYPES[suffix], "bundle_type_mismatch")
        image = name + "/" + executable
        require(image in code and product.files[image].executable, "missing_bundle_executable")
        require(code[image][0]["kind"] == ("dylib" if suffix == ".framework" else "execute"), "bundle_executable_type")
        if suffix == ".appex" and name != root:
            require(identifier.startswith(bundles[root]["identifier"] + "."), "extension_identifier_mismatch")
        value = info.get("MinimumOSVersion")
        minimum = None if value is None else parse_version(value, "invalid_bundle_minimum_os")
        require(minimum is not None or suffix == ".framework", "invalid_bundle_minimum_os")
        if minimum:
            require(minimum <= ceiling, "deployment_floor_mismatch")
            require(all(parse_version(row["minimum_os"], "macho_build_version") <= minimum for row in code[image]),
                    "bundle_minimum_os_mismatch")
        profile = product.files.get(name + "/embedded.mobileprovision")
        bundles[name] = {"identifier": identifier, "executable": executable,
                         "minimum_os": version_string(minimum) if minimum else None,
                         "profile_sha256": profile.sha256 if profile else None}
        executables.add(image)

    require(root in bundles, "missing_product_root")
    require(len({v["identifier"] for v in bundles.values()}) == len(bundles), "duplicate_bundle_identifier")
    for name, slices in code.items():
        if name in executables:
            continue
        path = Path(name)
        require(path.suffix == ".dylib" and path.parent.name == "Frameworks"
                and str(path.parent.parent) in bundles and slices[0]["kind"] == "dylib", "unexpected_macho_location")
    for name in product.files:
        path = Path(name)
        if path.name.casefold().endswith((".mobileprovision", ".provisionprofile")):
            require(path.name == "embedded.mobileprovision"
                    and str(path.parent) in bundles and path.parent.suffix in (".app", ".appex"), "unexpected_provisioning_profile")
    return bundles


def apple_tool(args: list[str], deadline: float) -> tuple[bytes, bytes]:
    limit = min(deadline, time.monotonic() + MAX_TOOL_SECONDS)
    tick(limit)
    try:
        process = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                   stdin=subprocess.DEVNULL, env={"PATH": "/usr/bin:/bin", "LC_ALL": "C"})
    except OSError as error:
        raise Rejected("apple_inspection_unavailable", unsupported=True) from error
    outputs = [bytearray(), bytearray()]
    try:
        with selectors.DefaultSelector() as selector:
            selector.register(process.stdout, selectors.EVENT_READ, 0)
            selector.register(process.stderr, selectors.EVENT_READ, 1)
            while selector.get_map():
                tick(limit)
                for key, _ in selector.select(max(0, limit - time.monotonic())):
                    block = os.read(key.fd, CHUNK)
                    if block:
                        output = outputs[key.data]
                        require(len(output) + len(block) <= MAX_METADATA, "apple_inspection_output_limit")
                        output.extend(block)
                    else:
                        selector.unregister(key.fileobj)
        try:
            rc = process.wait(timeout=max(0, limit - time.monotonic()))
        except subprocess.TimeoutExpired as error:
            raise Rejected("inspection_deadline") from error
        require(rc == 0, "apple_inspection_failed")
        return tuple(bytes(output) for output in outputs)
    finally:
        if process.poll() is None:
            process.kill()
            process.wait()
        process.stdout.close()
        process.stderr.close()


def profile_values(value, code: str) -> set[str]:
    require(isinstance(value, list) and len(value) <= MAX_ENTRIES and all(isinstance(s, str) and 0 < len(s) <= 255 for s in value), code)
    require(len(set(value)) == len(value), code)
    return set(value)


def permits(value: str, pattern: str) -> bool:
    if "*" not in pattern:
        return value == pattern
    return pattern.endswith(".*") and "*" not in pattern[:-1] and value.startswith(pattern[:-1])


def reconcile_profile(profile: dict, claims: dict, team: str, identifier: str, leaf: str, now: datetime) -> None:
    code = "profile_entitlement_mismatch"
    expires = profile.get("ExpirationDate")
    require(isinstance(expires, datetime), "invalid_profile_metadata")
    if expires.tzinfo is None:
        expires = expires.replace(tzinfo=timezone.utc)
    require(now < expires, "profile_expired")
    require("iOS" in profile_values(profile.get("Platform"), "invalid_profile_metadata"), code)
    require(team in profile_values(profile.get("TeamIdentifier"), "invalid_profile_metadata"), code)
    certificates = profile.get("DeveloperCertificates")
    require(isinstance(certificates, list) and all(isinstance(cert, bytes) for cert in certificates), "invalid_profile_metadata")
    require(any(hashlib.sha256(cert).hexdigest() == leaf for cert in certificates), "profile_signer_mismatch")
    require(claims.get("com.apple.developer.team-identifier") == team, code)
    prefix = profile_values(profile.get("ApplicationIdentifierPrefix"), "invalid_profile_metadata")
    app_id = claims.get("application-identifier")
    require(app_id in {p + "." + identifier for p in prefix} if isinstance(app_id, str) else False, code)
    allowed = profile.get("Entitlements")
    require(isinstance(allowed, dict), "invalid_profile_metadata")
    pattern = allowed.get("application-identifier")
    require(isinstance(pattern, str) and permits(app_id, pattern), code)
    team_claim = allowed.get("com.apple.developer.team-identifier", team)
    require(team_claim == team, code)
    for name in ("com.apple.security.application-groups", "keychain-access-groups"):
        values = profile_values(claims.get(name, []), code)
        granted = profile_values(allowed.get(name, []), code)
        matches = (lambda value: any(permits(value, p) for p in granted)) if name == "keychain-access-groups" else granted.__contains__
        require(all(matches(value) for value in values), code)
    if "get-task-allow" in claims:
        require(type(claims["get-task-allow"]) is bool, code)
        require(not claims["get-task-allow"] or allowed.get("get-task-allow") is True, code)


def signature_objects(bundles: dict, code: dict) -> dict:
    objects = {}
    executable_bundles = {f"{path}/{info['executable']}": path for path, info in bundles.items()}
    for path, rows in code.items():
        objects[executable_bundles.get(path, path)] = rows
    return objects


def signing(product: Product, mode: str, code: dict, bundles: dict, expected: dict) -> dict:
    objects = signature_objects(bundles, code)
    if mode == "unsigned":
        require(not expected and all(b["profile_sha256"] is None for b in bundles.values()), "signature_mode_mismatch")
        require(not any(s["signature_command"] for rows in code.values() for s in rows)
                and not any("_codesignature" in p.casefold().split("/") for p in product.names), "signature_mode_mismatch")
        return {"mode": "unsigned", "code_signatures_verified": 0, "profile_metadata_matched": 0}

    require(set(expected) == set(objects), "signature_inventory_mismatch")
    for rows in objects.values():
        require(all(row["signature_command"] for row in rows), "signature_mode_mismatch")
    app_profiles = {path for path in bundles if Path(path).suffix in (".app", ".appex")}
    observed_profiles = {path for path, value in bundles.items() if value["profile_sha256"] is not None}
    if mode == "apple":
        if app_profiles - observed_profiles:
            unsupported("profileless_apple_product_unsupported")
        require(app_profiles == observed_profiles, "signature_mode_mismatch")
    else:
        require(not observed_profiles, "signature_mode_mismatch")
    if sys.platform != "darwin":
        unsupported("apple_inspection_unavailable")

    root = "Payload/" + product.root
    for name, slices in sorted(objects.items()):
        entry = expected[name]
        require(isinstance(entry, dict) and set(entry) == {"identifier", "team", "entitlements_sha256", "certificate_sha256"},
                "invalid_signature_expectation")
        require(isinstance(entry["identifier"], str) and 0 < len(entry["identifier"]) <= 255
                and is_digest(entry["entitlements_sha256"]), "invalid_signature_expectation")
        team = entry["team"]
        require(team is None or (isinstance(team, str) and re.fullmatch(r"[A-Z0-9]{10}", team)),
                "invalid_signature_expectation")
        leaf = entry["certificate_sha256"]
        require(is_digest(leaf) if mode == "apple" else (leaf is None and team is None), "invalid_signature_expectation")
        if name in bundles:
            require(entry["identifier"] == bundles[name]["identifier"], "signature_identity_mismatch")
        if name in observed_profiles:
            require(team is not None and team == expected[root].get("team"), "signature_identity_mismatch")
        path = str(product.stage / name)
        args = ["/usr/bin/codesign", "--verify", "--strict", "--all-architectures"]
        if name == root:
            args.append("--deep")
        if mode == "apple":
            args += ["-R", "=anchor apple generic"]
        apple_tool([*args, path], product.deadline)

        claims = None
        for row in slices:
            directory = (tempfile.TemporaryDirectory(prefix="certificate-", dir=product.stage)
                         if mode == "apple" else nullcontext())
            with directory as certificate_root:
                args = ["/usr/bin/codesign", "--display", "--verbose=4", "--architecture", row["architecture"],
                        "--entitlements", "-", "--xml"]
                if certificate_root:
                    prefix = str(Path(certificate_root) / "signer")
                    args.append("--extract-certificates=" + prefix)
                stdout, stderr = apple_tool([*args, path], product.deadline)
                if certificate_root:
                    certificate = bounded_file(Path(prefix + "0"), MAX_METADATA)
                    require(hashlib.sha256(certificate).hexdigest() == leaf, "signature_identity_mismatch")
            metadata = dict(line.split("=", 1) for line in stderr.decode(errors="replace").splitlines() if "=" in line)
            actual_team = metadata.get("TeamIdentifier")
            if actual_team == "not set":
                actual_team = None
            require(metadata.get("Identifier") == entry["identifier"] and actual_team == team, "signature_identity_mismatch")
            require((metadata.get("Signature") == "adhoc") == (mode == "ad-hoc"), "signature_mode_mismatch")
            claims = properties(stdout, "invalid_signature_entitlements") if stdout else {}
            try:
                canonical_entitlements = plistlib.dumps(claims, fmt=plistlib.FMT_BINARY, sort_keys=True)
            except (TypeError, ValueError, RecursionError, OverflowError) as error:
                raise Rejected("invalid_signature_entitlements") from error
            require(hashlib.sha256(canonical_entitlements).hexdigest() == entry["entitlements_sha256"],
                    "signature_entitlements_mismatch")
        if name in observed_profiles:
            profile_bytes, _ = apple_tool(
                ["/usr/bin/security", "cms", "-D", "-i", path + "/embedded.mobileprovision"], product.deadline)
            profile = properties(profile_bytes, "invalid_profile_metadata")
            reconcile_profile(profile, claims, team, bundles[name]["identifier"], leaf, datetime.now(timezone.utc))
    return {"mode": mode, "code_signatures_verified": len(objects),
            "profile_metadata_matched": len(observed_profiles)}


def is_digest(value) -> bool:
    return isinstance(value, str) and HEX.fullmatch(value) is not None


def read_manifest(path: Path) -> dict:
    read = json_object(bounded_file(path, MAX_MANIFEST), "invalid_manifest")
    require(type(read.get("version")) is int, "invalid_manifest")
    if read["version"] != 1:
        unsupported("manifest_version_unsupported")
    require(set(read) == {"version", "mode", "platform", "root", "maximum_minimum_os", "artifact_sha256",
                         "files", "bundles", "signatures", "receipts"}, "invalid_manifest")
    require(isinstance(read["mode"], str), "invalid_manifest")
    if read["mode"] not in MODE:
        unsupported("signature_mode_unsupported")
    if read["platform"] not in PLATFORM.values():
        unsupported("product_platform_unsupported")
    if read["mode"] == "apple" and read["platform"] != "ios":
        unsupported("signature_platform_unsupported")
    root, = safe_parts(read["root"]) if isinstance(read["root"], str) and "/" not in read["root"] else ("",)
    require(root.endswith((".app", ".appex")) and len(root) > 5, "invalid_product_root")
    require(is_digest(read["artifact_sha256"]), "invalid_manifest")
    for key in ("files", "bundles", "signatures", "receipts"):
        require(isinstance(read[key], dict) and len(read[key]) <= MAX_ENTRIES, "invalid_manifest")
    require(all(is_digest(digest) for digest in read["files"].values()), "invalid_manifest")
    return read


def review_receipts(root: Path, expected: dict, artifact: str, product: Product, linkage: str) -> dict:
    require(set(expected) == {"linkage", "sources", "notices"}, "receipt_inventory_mismatch")
    verified = {}
    filenames = set()
    for kind, record in sorted(expected.items()):
        require(isinstance(record, dict) and set(record) == {"file", "sha256"} and is_digest(record["sha256"]),
                "invalid_receipt_reference")
        chunks = safe_parts(record["file"])
        require(len(chunks) == 1 and chunks[0] not in filenames, "invalid_receipt_reference")
        filenames.add(chunks[0])
        data = bounded_file(root / chunks[0], MAX_MANIFEST)
        digest = hashlib.sha256(data).hexdigest()
        require(digest == record["sha256"], "receipt_digest_mismatch")
        receipt = json_object(data, "invalid_receipt")
        require(receipt.get("artifact_sha256") == artifact, "receipt_artifact_mismatch")
        if kind == "linkage":
            require(receipt.get("linkage_sha256") == linkage, "linkage_mismatch")
        if kind == "sources":
            revision = receipt.get("revision")
            require(isinstance(revision, str) and re.fullmatch(r"(?:[a-f0-9]{40}|[a-f0-9]{64})", revision)
                    and is_digest(receipt.get("inputs_sha256")), "invalid_source_receipt")
        if kind == "notices":
            resources = receipt.get("resources")
            require(isinstance(resources, dict) and len(resources) <= MAX_ENTRIES, "invalid_notice_receipt")
            for path, file_hash in resources.items():
                file = product.files.get(path)
                require(file is not None and file.sha256 == file_hash, "notice_mismatch")
        verified[kind] = digest
    return verified


def observe_product(product: Product, platform: str, ceiling: tuple) -> tuple[dict, dict]:
    """Read the staged Mach-O and bundle closure without assigning qualification."""
    code = {}
    for path, file in sorted(product.files.items()):
        tick(product.deadline)
        if file.magic in MACH_64 or file.magic in FAT or file.magic in OTHER_MACH:
            rows = macho(product.stage / path, file)
            require(all(row["platform"] == platform for row in rows), "product_platform_mismatch")
            require(all(parse_version(row["minimum_os"], "macho_build_version") <= ceiling for row in rows),
                    "deployment_floor_mismatch")
            code[path] = rows
        elif file.executable or file.magic in (b"\x7fELF", b"!<ar"):
            unsupported("non_macho_executable_unsupported")
        elif file.magic == b"bpli":
            reject_pairing_plist(product.stage / path)
    return code, bundle_layout(product, code, ceiling)


def inspect(candidate: Path, expected: dict, receipt_root: Path, scratch: Path) -> dict:
    deadline = time.monotonic() + MAX_SECONDS
    ceiling = parse_version(expected["maximum_minimum_os"], "invalid_deployment_floor")
    root = expected["root"]
    kind = candidate.suffix.lower()
    if kind == ".ipa":
        require(root.endswith(".app"), "unexpected_product_root")
    elif kind in (".app", ".appex"):
        require(candidate.name == root, "unexpected_product_root")
    else:
        unsupported("candidate_kind_unsupported")
    scratch_info = scratch.lstat()
    require(stat.S_ISDIR(scratch_info.st_mode) and scratch_info.st_uid == os.getuid()
            and scratch_info.st_mode & 0o022 == 0 and receipt_root.is_dir() and not receipt_root.is_symlink(),
            "private_directory_required")
    absolute = candidate.resolve(strict=True)
    require(not candidate.is_symlink() and not scratch.resolve(strict=True).is_relative_to(absolute), "unsafe_candidate_path")
    with tempfile.TemporaryDirectory(prefix="bystore-ipa-", dir=scratch) as area:
        product = Product(Path(area), root, deadline)
        artifact = product.read_ipa(candidate) if kind == ".ipa" else product.read_directory(candidate)
        require(product.files.keys() == expected["files"].keys(), "file_inventory_mismatch")
        require(all(file.sha256 == expected["files"][p] for p, file in product.files.items()), "file_digest_mismatch")
        require(artifact == expected["artifact_sha256"], "artifact_digest_mismatch")

        code, bundles = observe_product(product, expected["platform"], ceiling)
        require(bundles == expected["bundles"], "bundle_inventory_mismatch")
        # Layout, byte and receipt mismatches refuse before native signature tools run.
        linkage = canonical_digest(code)
        verified = review_receipts(receipt_root, expected["receipts"], artifact, product, linkage)
        signatures = signing(product, expected["mode"], code, bundles, expected["signatures"])
        return {
            "status": "verified_inspection", "artifact_sha256": artifact, "kind": kind[1:],
            "artifact_digest_kind": "file_sha256" if kind == ".ipa" else "product_tree_v1_sha256",
            "platform": expected["platform"], "maximum_minimum_os": version_string(ceiling),
            "file_count": len(product.files), "expanded_bytes": product.total_bytes,
            "bundles": bundles, "code": code, "linkage_sha256": linkage, "receipts": verified,
            "signature": signatures, "provisioning_authority": "not_assessed",
            "physical_install": "not_run", "physical_update": "not_run", "distribution": "not_assessed",
        }


class Parser(argparse.ArgumentParser):
    def error(self, message):
        raise Rejected("invalid_arguments")


def main(argv=None) -> int:
    parser = Parser(description=__doc__, epilog=(
        "The v1 manifest declares mode (unsigned, ad-hoc or apple), platform, root, maximum_minimum_os, "
        "artifact_sha256, all Payload-relative file hashes, bundles, signatures and linkage/sources/notices receipt "
        "file digests. The apple mode requires Apple-anchored, provisioned device artifacts. A verified inspection "
        "records scoped evidence for the reviewed bytes. Qualification requires the owning workflow."))
    parser.add_argument("--candidate", required=True, type=Path)
    parser.add_argument("--manifest", required=True, type=Path)
    parser.add_argument("--receipts", required=True, type=Path)
    parser.add_argument("--scratch", required=True, type=Path)
    try:
        args = parser.parse_args(argv)
        expected = read_manifest(args.manifest)
        result = inspect(args.candidate, expected, args.receipts, args.scratch)
    except Rejected as error:
        result = {"status": "unsupported" if error.unsupported else "rejected", "code": error.code}
    except (zipfile.BadZipFile, EOFError, UnicodeError, NotImplementedError, struct.error, zlib.error):
        result = {"status": "rejected", "code": "invalid_product_format"}
    except OSError:
        result = {"status": "rejected", "code": "input_or_scratch_unavailable"}
    except KeyboardInterrupt:
        result = {"status": "rejected", "code": "inspection_cancelled"}
    print(json.dumps(result, indent=2, sort_keys=True))
    return {"verified_inspection": 0, "rejected": 1, "unsupported": 2}[result["status"]]


if __name__ == "__main__":
    sys.exit(main())
