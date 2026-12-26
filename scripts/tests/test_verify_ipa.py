"""Contract fixtures for the host-only IPA inspector and its Swift CLI tests."""
from copy import deepcopy
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import plistlib
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch
import warnings
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import verify_ipa as ipa


APP = "Fixture.app"
ROOT = f"Payload/{APP}"
WIDGET = f"{ROOT}/PlugIns/FixtureWidget.appex"
NOTICE = f"{ROOT}/LICENSE"
MAIN = f"{ROOT}/Fixture"
EXTENSION = f"{WIDGET}/FixtureWidget"
FRAMEWORK = f"{ROOT}/Frameworks/Example.framework"
LIBRARY = f"{FRAMEWORK}/Example"
SYSTEM_LINK = "/usr/lib/libSystem.B.dylib"
FICTIONAL_REVISION = "a" * 40
IDENTITY_FIXTURES = Path(__file__).resolve().parents[2] / "Packages/ByStoreInfrastructure/Tests/Resources/BSTIDN0002"


def sha(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def json_bytes(value) -> bytes:
    return (json.dumps(value, ensure_ascii=False, sort_keys=True, indent=2) + "\n").encode()


def put_json(path: Path, value) -> None:
    path.write_bytes(json_bytes(value))


def expected_slice(*, architecture="arm64", platform="ios", minimum="15.0.0", kind="execute"):
    return {"architecture": architecture, "kind": kind, "platform": platform, "minimum_os": minimum,
            "sdk": "27.3.0", "signature_command": False, "rpaths": [],
            "links": [{"kind": "load", "path": SYSTEM_LINK}]}


def thin_image(*, subtype=0, platform=2, minimum=0xF0000, kind=2, encrypted=False):
    dylib = SYSTEM_LINK.encode() + b"\0"
    dylib += bytes(-(24 + len(dylib)) % 8)
    commands = [
        struct.pack("<6I", 0x32, 24, platform, minimum, 0x1B0300, 0),
        struct.pack("<6I", 0xC, 24 + len(dylib), 24, 0, 0, 0) + dylib,
    ]
    if encrypted:
        commands.append(struct.pack("<6I", 0x2C, 24, 0, 0, 1, 0))
    header = struct.pack("<8I", 0xFEEDFACF, 0x100000C, subtype, kind,
                         len(commands), sum(map(len, commands)), 0, 0)
    return header + b"".join(commands)


def fat_image(*, use_64=False, overlap=False):
    first, second = thin_image(), thin_image(subtype=2)
    layout = ">iiQQII" if use_64 else ">iiIII"
    offset = 256
    other = offset if overlap else 512
    arch = lambda cpu, start, data: struct.pack(
        layout, 0x100000C, cpu, start, len(data), 8, *([0] if use_64 else [])
    )
    table = struct.pack(">II", 0xCAFEBABF if use_64 else 0xCAFEBABE, 2)
    table += arch(0, offset, first) + arch(2, other, second)
    return table.ljust(offset, b"\0") + first.ljust(256, b"\0") + second


def configuration(identifier, executable, package_type="APPL", min_os="15.0"):
    return plistlib.dumps({"CFBundleIdentifier": identifier, "CFBundleExecutable": executable,
                           "CFBundlePackageType": package_type, "MinimumOSVersion": min_os})


def contents():
    return {
        f"{ROOT}/Info.plist": configuration("org.example.inspection", "Fixture"),
        MAIN: thin_image(),
        f"{WIDGET}/Info.plist": configuration("org.example.inspection.widget", "FixtureWidget", "XPC!"),
        EXTENSION: thin_image(),
        f"{FRAMEWORK}/Info.plist": configuration("org.example.packaged.framework", "Example", "FMWK"),
        LIBRARY: thin_image(kind=6),
        NOTICE: b"Synthetic fixture notice.",
    }


def expected_bundles():
    result = {}
    for path, identifier, executable in (
        (ROOT, "org.example.inspection", "Fixture"),
        (WIDGET, "org.example.inspection.widget", "FixtureWidget"),
        (FRAMEWORK, "org.example.packaged.framework", "Example"),
    ):
        result[path] = {"identifier": identifier, "executable": executable, "minimum_os": "15.0.0",
                        "profile_sha256": None}
    return result


def mode_for(path: str) -> int:
    return 0o755 if path in {MAIN, EXTENSION, LIBRARY} else 0o644


def make_zip(path: Path, entries, compression=zipfile.ZIP_DEFLATED) -> None:
    with warnings.catch_warnings():
        warnings.simplefilter("ignore", UserWarning)
        with zipfile.ZipFile(path, "w") as archive:
            for name, value in entries:
                data, kind = value if isinstance(value, tuple) else (value, stat.S_IFREG)
                info = zipfile.ZipInfo(name)
                info.create_system = 3
                info.compress_type = compression
                info.external_attr = (kind | mode_for(name)) << 16
                archive.writestr(info, data)


def product_tree_digest(entries):
    directories = {str(parent) for name in entries for parent in Path(name).parents if str(parent) != "."}
    return ipa.canonical_digest({
        "directories": sorted(directories),
        "files": {name: {"sha256": sha(data), "size": len(data), "executable": mode_for(name) == 0o755}
                  for name, data in entries.items()},
    })


def bind_with_receipts(directory, artifact, entries, *, bundles=None, code=None, mode="unsigned", signatures=None,
                       notices=None):
    if code is None:
        code = {MAIN: [expected_slice()], EXTENSION: [expected_slice()], LIBRARY: [expected_slice(kind="dylib")]}
    if notices is None:
        notices = {NOTICE: sha(entries[NOTICE])}
    records = {
        "linkage": {"artifact_sha256": artifact, "linkage_sha256": ipa.canonical_digest(code)},
        "sources": {"artifact_sha256": artifact, "revision": FICTIONAL_REVISION, "inputs_sha256": "b" * 64},
        "notices": {"artifact_sha256": artifact, "resources": notices},
    }
    refs = {}
    for key, record in records.items():
        name = f"{key}.json"
        data = json_bytes(record)
        (directory / name).write_bytes(data)
        refs[key] = {"file": name, "sha256": sha(data)}
    return {"version": 1, "mode": mode, "platform": "ios", "root": APP,
            "maximum_minimum_os": "15.0", "artifact_sha256": artifact,
            "files": {path: sha(data) for path, data in entries.items()},
            "bundles": expected_bundles() if bundles is None else bundles,
            "signatures": signatures or {}, "receipts": refs}


def fixture(directory: Path, variant="valid") -> list[str]:
    directory.mkdir()
    scratch = directory / "scratch"
    scratch.mkdir(mode=0o700)
    receipts = directory / "receipts"
    receipts.mkdir(mode=0o700)
    entries = contents()
    values = list(entries.items())
    candidate = directory / "candidate.ipa"
    if variant == "duplicate":
        values.append((MAIN, entries[MAIN]))
    if variant == "unsafe":
        values.append((ROOT + "/Extras/../unused.txt", b"fixture"))
    if variant == "layout":
        values.append(("Supplemental/base.txt", b"fixture"))
    if variant == "protected":
        values.append((ROOT + "/private-fixture.p12", b"unrelated fake payload"))
    if variant == "missing":
        values = [item for item in values if item[0] != f"{ROOT}/Info.plist"]
    make_zip(candidate, values)
    data = bind_with_receipts(receipts, sha(candidate.read_bytes()), entries)
    if variant == "identity":
        data["bundles"][WIDGET]["identifier"] = "org.example.inspection.different"
    if variant == "apple":
        data["mode"] = "apple"
        data["signatures"] = {path: {"identifier": row["identifier"], "team": "EXAMPLETEA",
                                     "entitlements_sha256": "e" * 64, "certificate_sha256": "f" * 64}
                              for path, row in data["bundles"].items()}
    manifest = directory / "manifest.json"
    put_json(manifest, data)
    return ["--candidate", str(candidate), "--manifest", str(manifest), "--receipts", str(receipts),
            "--scratch", str(scratch)]


class IPAInspectionTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.directory = Path(self.temporary.name)
        self.args = fixture(self.directory / "case")
        self.base = self.directory / "case"
        self.candidate = self.base / "candidate.ipa"
        self.manifest_path = self.base / "manifest.json"
        self.manifest = json.loads(self.manifest_path.read_bytes())
        self.receipts = self.base / "receipts"
        self.scratch = self.base / "scratch"

    def inspect(self):
        return ipa.inspect(self.candidate, self.manifest, self.receipts, self.scratch)

    def rejected(self, code, *, unsupported=False):
        with self.assertRaises(ipa.Rejected) as error:
            self.inspect()
        self.assertEqual(error.exception.code, code)
        self.assertEqual(error.exception.unsupported, unsupported)
        self.assertEqual(list(self.scratch.iterdir()), [])

    def replace_archive(self, entries, *, bind=False, mode="unsigned", compression=zipfile.ZIP_DEFLATED,
                        code=None, bundles=None):
        items = list(entries.items()) if isinstance(entries, dict) else list(entries)
        make_zip(self.candidate, items, compression=compression)
        if bind:
            self.manifest = bind_with_receipts(self.receipts, sha(self.candidate.read_bytes()), dict(items),
                                               code=code, bundles=bundles, mode=mode)

    def change_receipt(self, kind, **changes):
        item = self.receipts / self.manifest["receipts"][kind]["file"]
        value = json.loads(item.read_bytes())
        value.update(changes)
        put_json(item, value)
        self.manifest["receipts"][kind]["sha256"] = sha(item.read_bytes())

    def test_exact_unsigned_archive_recursively_matches_bytes_and_receipts(self):
        before = self.candidate.read_bytes()
        result = self.inspect()
        self.assertEqual(result["status"], "verified_inspection")
        self.assertEqual(result["signature"], {"mode": "unsigned", "code_signatures_verified": 0,
                                               "profile_metadata_matched": 0})
        self.assertEqual(result["bundles"], expected_bundles())
        self.assertEqual(result["code"], {MAIN: [expected_slice()], EXTENSION: [expected_slice()],
                                          LIBRARY: [expected_slice(kind="dylib")]})
        self.assertEqual(result["receipts"], {key: value["sha256"] for key, value in self.manifest["receipts"].items()})
        self.assertEqual(result["physical_install"], "not_run")
        self.assertEqual(result["physical_update"], "not_run")
        self.assertEqual(result["distribution"], "not_assessed")
        self.assertEqual(result["provisioning_authority"], "not_assessed")
        self.assertEqual(self.inspect(), result)
        self.assertEqual(self.candidate.read_bytes(), before)
        self.assertEqual(list(self.scratch.iterdir()), [])

    def test_loose_product_and_ipa_share_linkage_but_have_separate_artifact_digests(self):
        archive = self.inspect()
        entries = contents()
        candidate = self.directory / APP
        for path, value in entries.items():
            dest = self.directory / path.removeprefix("Payload/")
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(value)
            dest.chmod(mode_for(path))
        self.candidate = candidate
        self.manifest = bind_with_receipts(self.receipts, product_tree_digest(entries), entries)
        result = self.inspect()
        self.assertEqual(result["artifact_digest_kind"], "product_tree_v1_sha256")
        self.assertEqual(result["artifact_sha256"], product_tree_digest(entries))
        self.assertNotEqual(result["artifact_sha256"], archive["artifact_sha256"])
        self.assertEqual(result["linkage_sha256"], archive["linkage_sha256"])
        self.assertEqual(result["bundles"], archive["bundles"])

    def test_standalone_widget_uses_its_reviewed_identity_without_a_host_bundle(self):
        candidate = self.directory / "FixtureWidget.appex"
        candidate.mkdir()
        (candidate / "Info.plist").write_bytes(configuration("org.example.inspection.widget", "FixtureWidget", "XPC!"))
        (candidate / "FixtureWidget").write_bytes(thin_image())
        (candidate / "FixtureWidget").chmod(0o755)
        prefix = "Payload/FixtureWidget.appex"
        executable = prefix + "/FixtureWidget"
        entries = {prefix + "/" + p.name: p.read_bytes() for p in candidate.iterdir()}
        tree = {"directories": ["Payload", prefix], "files": {
            path: {"sha256": sha(value), "size": len(value), "executable": path == executable}
            for path, value in entries.items()
        }}
        bundles = {prefix: expected_bundles()[WIDGET]}
        self.manifest = bind_with_receipts(self.receipts, ipa.canonical_digest(tree), entries, bundles=bundles,
                                           code={executable: [expected_slice()]}, notices={})
        self.manifest["root"] = candidate.name
        self.candidate = candidate
        result = self.inspect()
        self.assertEqual(result["artifact_digest_kind"], "product_tree_v1_sha256")
        self.assertEqual(result["bundles"], bundles)

    def test_missing_and_unreviewed_members_are_rejected(self):
        entries = contents()
        entries.pop(NOTICE)
        self.replace_archive(entries)
        self.rejected("file_inventory_mismatch")
        entries = contents()
        self.replace_archive({**entries, f"{ROOT}/additional.txt": b"additional"})
        self.rejected("file_inventory_mismatch")

    def test_changed_member_rejects_even_when_path_matches(self):
        entries = contents()
        entries[NOTICE] += b" different"
        self.replace_archive(entries)
        self.rejected("file_digest_mismatch")

    def test_correct_members_with_wrong_outer_digest_are_rejected(self):
        self.manifest["artifact_sha256"] = "d" * 64
        self.rejected("artifact_digest_mismatch")

    def test_exact_duplicate_is_rejected(self):
        entries = list(contents().items())
        self.replace_archive(entries + [entries[0]])
        self.rejected("duplicate_path")

    def test_case_unicode_and_file_directory_collisions_fail(self):
        original = list(contents().items())
        for entries in (
            [(ROOT + "/Å.txt", b"a"), (ROOT + "/A\u030a.txt", b"b")],
            [(ROOT + "/nested/a.txt", b"a"), (ROOT + "/Nested/b.txt", b"b")],
            [(ROOT + "/one", b"a"), (ROOT + "/one/another.txt", b"b")],
        ):
            with self.subTest(entries=entries):
                self.replace_archive(original + entries)
                self.rejected("path_collision")

    def test_noncanonical_names_refuse_before_copy(self):
        for unsafe in ("../outside", ROOT + "/../unnamed", ROOT + "/./noted", ROOT + "//path",
                       ROOT + "/folder\\other", ROOT + "/control\x07", ROOT + "/with:delimiter"):
            with self.subTest():
                self.replace_archive({**contents(), unsafe: b"ignored"})
                self.rejected("unsafe_path")
        self.assertFalse((self.directory / "outside").exists())

    def test_archive_nonregular_entries_do_not_become_files(self):
        self.replace_archive({**contents(), f"{ROOT}/alias": (b"Info.plist", stat.S_IFLNK)})
        self.rejected("unsafe_file_type")

    def test_invalid_archive_and_unsupported_compression_are_structured(self):
        self.candidate.write_bytes(b"not an ipa archive")
        self.rejected("archive_size")
        self.replace_archive(contents(), compression=zipfile.ZIP_BZIP2)
        self.rejected("archive_compression_unsupported", unsupported=True)

    def test_directory_size_and_member_limits_are_independent(self):
        with patch.object(ipa, "MAX_ENTRIES", 6):
            self.rejected("archive_directory_limit")
        with patch.object(ipa, "MAX_MEMBER", 20):
            self.rejected("member_limit")
        with patch.object(ipa, "MAX_EXPANDED", 20):
            self.rejected("expanded_limit")

    def test_out_of_scope_roots_do_not_fall_back_to_first_app(self):
        self.replace_archive({**contents(), "Payload/Another.app/Info.plist": b"synthetic"})
        self.rejected("unexpected_product_root")
        self.replace_archive({**contents(), "Extra/notice": b"synthetic"})
        self.rejected("archive_layout_unsupported", unsupported=True)

    def test_protected_filenames_are_rejected_even_when_review_manifest_lists_them(self):
        for path in (f"{ROOT}/fixture.p12", f"{ROOT}/SomeTests.xctest/file", f"{ROOT}/ADI/opaque",
                     f"{ROOT}/pairingrecord.plist"):
            with self.subTest(path=path):
                self.replace_archive({**contents(), path: b"synthetic"}, bind=True)
                self.rejected("protected_material")

    def test_unsigned_mode_rejects_even_a_declared_provisioning_profile(self):
        path = f"{ROOT}/embedded.mobileprovision"
        data = b"synthetic metadata"
        bundles = expected_bundles()
        bundles[ROOT]["profile_sha256"] = sha(data)
        self.replace_archive({**contents(), path: data}, bind=True, bundles=bundles)
        self.rejected("signature_mode_mismatch")

    def test_private_material_marker_is_detected_across_buffer_boundary(self):
        marker = b"-----BEGIN " + b"OPENSSH PRIVATE KEY-----"
        data = b"fixture".ljust(ipa.CHUNK - 9, b"0") + marker
        self.replace_archive({**contents(), ROOT + "/harmless.txt": data}, bind=True)
        self.rejected("protected_material")

    def test_der_private_material_is_rejected_at_the_bound_output(self):
        resource = f"{WIDGET}/continuity.dat"
        for name in ("unprotected-nomac-keybag.p12", "legacy-3des.p12", "synthetic-key.pk8"):
            with self.subTest(format=name):
                entries = {**contents(), resource: (IDENTITY_FIXTURES / name).read_bytes()}
                self.replace_archive(entries, bind=True)
                self.rejected("protected_material")

    def test_der_private_material_is_rejected_in_the_bound_loose_bundle(self):
        resource = f"{ROOT}/continuity.dat"
        entries = {**contents(), resource: (IDENTITY_FIXTURES / "synthetic-key.pk8").read_bytes()}
        self.candidate = self.base / APP
        for name, value in entries.items():
            path = self.base / name.removeprefix("Payload/")
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(value)
            path.chmod(mode_for(name))
        self.manifest = bind_with_receipts(self.receipts, product_tree_digest(entries), entries)
        self.rejected("protected_material")

    def test_public_der_certificate_is_admitted_at_the_bound_output(self):
        digest_info = bytes.fromhex("3031300d060960864801650304020105000420") + bytes(32)
        self.replace_archive({
            **contents(), f"{WIDGET}/authority.der": (IDENTITY_FIXTURES / "synthetic-cert.der").read_bytes(),
            f"{ROOT}/digestInfo.der": digest_info,
        }, bind=True)
        self.assertEqual(self.inspect()["status"], "verified_inspection")

    def test_detached_der_key_bags_and_bstx_container_are_refused(self):
        # Structural fixtures carry dummy bytes. Product inspection must never unpack key material.
        bag = bytes.fromhex("3010060b2a864886f70d010c0a0101a00100")
        encrypted = bytes.fromhex("3010300b06092a864886f70d01050d040100")
        bstx = b"BSTX\x00\x01\x01" + bytes(32) + (1).to_bytes(8, "big") + bytes(17)
        for name, payload in (("bag", bag), ("encrypted-key", encrypted), ("bstx", bstx)):
            with self.subTest(format=name):
                self.replace_archive({**contents(), f"{ROOT}/resource.bin": payload}, bind=True)
                self.rejected("protected_material")

    def test_recognized_pairing_keys_in_a_binary_plist_are_refused_under_an_opaque_name(self):
        record = plistlib.dumps({"HostPrivateKey": b"synthetic protection sentinel", "HostID": "fixture"},
                                fmt=plistlib.FMT_BINARY)
        self.replace_archive({**contents(), ROOT + "/resource.dat": record}, bind=True)
        self.rejected("protected_material")

    def test_wrong_nested_identifier_is_rejected_at_exact_same_artifact(self):
        self.manifest["bundles"][WIDGET]["identifier"] = "org.example.inspection.newwidget"
        self.rejected("bundle_inventory_mismatch")

    def test_missing_or_malformed_nested_info_fails_at_bundle_boundary(self):
        entries = contents()
        entries.pop(WIDGET + "/Info.plist")
        self.replace_archive(entries, bind=True)
        self.rejected("missing_bundle_info")
        entries[WIDGET + "/Info.plist"] = b"<plist><dict>not closed"
        self.replace_archive(entries, bind=True)
        self.rejected("invalid_bundle_info")

    def test_nested_target_minimum_os_cannot_select_newer_runtime(self):
        entries = contents()
        entries[EXTENSION] = thin_image(minimum=0x110000)
        self.replace_archive(entries, bind=True)
        self.rejected("deployment_floor_mismatch")

    def test_simulator_and_device_slices_are_distinguished(self):
        entries = contents()
        entries[MAIN] = thin_image(platform=7)
        self.replace_archive(entries, bind=True)
        self.rejected("product_platform_mismatch")
        entries[MAIN] = thin_image(platform=3)
        self.replace_archive(entries, bind=True)
        self.rejected("macho_platform_unsupported", unsupported=True)

    def test_encrypted_code_and_non_macho_executables_are_explicitly_unsupported(self):
        entries = contents()
        entries[MAIN] = thin_image(encrypted=True)
        self.replace_archive(entries, bind=True)
        self.rejected("encrypted_macho_unsupported", unsupported=True)
        entries[MAIN] = b"non-Mach-O executable"
        self.replace_archive(entries, bind=True)
        self.rejected("non_macho_executable_unsupported", unsupported=True)

    def test_undeclared_code_location_is_rejected_even_with_matching_file_hash(self):
        entries = {**contents(), ROOT + "/icon.dat": thin_image()}
        self.replace_archive(entries, bind=True)
        self.rejected("unexpected_macho_location")

    def test_fat32_and_fat64_slices_each_bind_architecture_and_platform(self):
        for use64 in (False, True):
            with self.subTest(use64=use64):
                entries = {**contents(), MAIN: fat_image(use_64=use64)}
                code = {MAIN: [expected_slice(), expected_slice(architecture="arm64e")],
                        EXTENSION: [expected_slice()], LIBRARY: [expected_slice(kind="dylib")]}
                self.replace_archive(entries, bind=True, code=code)
                self.assertEqual(self.inspect()["code"], code)

    def test_macho_overlap_and_truncated_load_tables_are_rejected(self):
        self.replace_archive({**contents(), MAIN: fat_image(overlap=True)}, bind=True)
        self.rejected("macho_slice_overlap")
        self.replace_archive({**contents(), MAIN: thin_image()[:48]}, bind=True)
        self.rejected("macho_range")

    def test_receipt_digest_subject_and_payload_must_all_match(self):
        path = self.receipts / "linkage.json"
        original = path.read_bytes()
        path.write_bytes(original + b"\n")
        self.rejected("receipt_digest_mismatch")
        path.write_bytes(original)
        self.change_receipt("linkage", artifact_sha256="e" * 64)
        self.rejected("receipt_artifact_mismatch")
        self.change_receipt("linkage", artifact_sha256=self.manifest["artifact_sha256"], linkage_sha256="c" * 64)
        self.rejected("linkage_mismatch")

    def test_notice_receipt_requires_actual_bytes_in_product(self):
        self.change_receipt("notices", resources={NOTICE: "c" * 64})
        self.rejected("notice_mismatch")

    def test_each_missing_release_receipt_fails_before_signature_assessment(self):
        complete = dict(self.manifest["receipts"])
        original_artifact = self.candidate.read_bytes()
        for missing in ("linkage", "sources", "notices"):
            with self.subTest(missing=missing):
                self.manifest["receipts"] = {name: record for name, record in complete.items() if name != missing}
                self.rejected("receipt_inventory_mismatch")
        self.manifest["receipts"] = complete
        self.assertEqual(self.inspect()["status"], "verified_inspection")
        self.assertEqual(self.candidate.read_bytes(), original_artifact)

    def test_bound_source_receipt_requires_revision_and_inputs_identity(self):
        for key, value in (("revision", "unverified-source"), ("inputs_sha256", None)):
            with self.subTest(key=key):
                self.replace_archive(contents(), bind=True)
                self.change_receipt("sources", **{key: value})
                self.rejected("invalid_source_receipt")

    def test_release_inventory_cannot_admit_the_opt_in_device_runner(self):
        bundled_test_info = f"{ROOT}/PlugIns/ByStoreDeviceAcceptanceTests.xctest/Info.plist"
        self.replace_archive({**contents(), bundled_test_info: b"synthetic test metadata"}, bind=True)
        self.rejected("protected_material")

    def test_image_floor_is_independent_of_an_unchanged_ios_15_plist(self):
        for major in (15, 16, 17):
            with self.subTest(major=major):
                self.replace_archive({**contents(), MAIN: thin_image(minimum=major << 16)}, bind=True)
                if major == 15:
                    self.assertEqual(self.inspect()["code"][MAIN][0]["minimum_os"], "15.0.0")
                else:
                    self.rejected("deployment_floor_mismatch")

    def test_unsigned_bytes_fail_before_any_apple_signature_inspection(self):
        for claimed in ("ad-hoc", "apple"):
            self.manifest["mode"] = claimed
            unsigned_expectation = {
                "identifier": "org.example.inspection", "team": None,
                "entitlements_sha256": "f" * 64, "certificate_sha256": None,
            }
            self.manifest["signatures"] = {p: unsigned_expectation for p in (ROOT, WIDGET, FRAMEWORK)}
            with patch.object(ipa, "apple_tool") as apple_tool:
                self.rejected("signature_mode_mismatch")
                apple_tool.assert_not_called()

    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("xcrun"), "Apple code signing is a macOS host test")
    def test_native_ad_hoc_integrity_is_independent_of_artifact_receipts(self):
        destination = self.directory / APP
        destination.mkdir()
        (destination / "Info.plist").write_bytes(configuration("org.example.inspection", "Fixture"))
        (destination / "LICENSE").write_bytes(b"synthetic notice")
        executable = destination / "Fixture"
        sdk = subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--show-sdk-version"], text=True).strip()
        to_sdk = ipa.version_string(ipa.parse_version(sdk, "fixture_sdk"))
        subprocess.run(["xcrun", "--sdk", "iphoneos", "clang", "-target", "arm64-apple-ios15.0",
                        "-x", "c", "-", "-o", str(executable)], input=b"int main(void) { return 0; }",
                       check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(destination)],
                       check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
        self.candidate = destination
        bundle = {ROOT: expected_bundles()[ROOT]}
        image = expected_slice()
        image.update(sdk=to_sdk, signature_command=True)
        signature = {ROOT: {"identifier": "org.example.inspection", "team": None, "certificate_sha256": None,
                            "entitlements_sha256": sha(plistlib.dumps({}, fmt=plistlib.FMT_BINARY))}}

        def reviewed_bytes():
            entries = {str(Path("Payload") / p.relative_to(self.directory)): p.read_bytes()
                       for p in destination.rglob("*") if p.is_file()}
            return bind_with_receipts(self.receipts, product_tree_digest(entries), entries,
                                      bundles=bundle, code={MAIN: [image]}, mode="ad-hoc", signatures=signature)

        self.manifest = reviewed_bytes()
        value = self.inspect()
        self.assertEqual(value["signature"]["mode"], "ad-hoc")
        self.assertEqual(value["signature"]["code_signatures_verified"], 1)
        self.assertEqual(value["provisioning_authority"], "not_assessed")
        self.assertEqual(value["physical_install"], "not_run")
        self.assertEqual(value["physical_update"], "not_run")
        self.assertEqual(value["distribution"], "not_assessed")

        self.manifest["mode"] = "unsigned"
        self.manifest["signatures"] = {}
        self.rejected("signature_mode_mismatch")
        self.manifest = reviewed_bytes()
        (destination / "LICENSE").write_bytes(b"changed after fixture signing")
        self.manifest = reviewed_bytes()
        self.rejected("apple_inspection_failed")

    def test_provisioning_fields_require_same_signer_team_subject_and_permitted_groups(self):
        certificate = b"opaque synthetic public certificate"
        profile = {"Platform": ["iOS"], "ExpirationDate": datetime(2035, 1, 1),
                   "DeveloperCertificates": [certificate], "TeamIdentifier": ["EXAMPLETEA"],
                   "ApplicationIdentifierPrefix": ["EXAMPLEAPP"], "Entitlements": {
                       "application-identifier": "EXAMPLEAPP.*", "keychain-access-groups": ["EXAMPLEAPP.*"],
                       "com.apple.security.application-groups": ["group.example.inspector"],
                   }}
        claims = {"application-identifier": "EXAMPLEAPP.org.example.inspection",
                  "com.apple.developer.team-identifier": "EXAMPLETEA",
                  "com.apple.security.application-groups": ["group.example.inspector"],
                  "keychain-access-groups": ["EXAMPLEAPP.shared"], "get-task-allow": False}

        def review(values=claims, *, leaf=sha(certificate), team="EXAMPLETEA", year=2029):
            ipa.reconcile_profile(profile, values, team, "org.example.inspection", leaf,
                                  datetime(year, 1, 1, tzinfo=timezone.utc))

        review()
        with self.assertRaisesRegex(ipa.Rejected, "^profile_signer_mismatch$"):
            review(leaf="e" * 64)
        with self.assertRaisesRegex(ipa.Rejected, "^profile_expired$"):
            review(year=2035)
        for key, value in (("application-identifier", "EXAMPLEAPP.org.example.another"),
                           ("com.apple.developer.team-identifier", "OTHERTEAM"),
                           ("com.apple.security.application-groups", ["group.example.foreign"]),
                           ("keychain-access-groups", ["FOREIGNAPP.shared"]),
                           ("get-task-allow", True)):
            with self.subTest(key=key), self.assertRaisesRegex(ipa.Rejected, "^profile_entitlement_mismatch$"):
                review({**claims, key: value})

    def test_cli_returns_typed_redacted_diagnostic_and_does_not_change_archive(self):
        secret = "FixturePrivateSentinelZZ"
        self.replace_archive({**contents(), ROOT + f"/{secret}.p12": b"synthetic"})
        before = self.candidate.read_bytes()
        status = subprocess.run([sys.executable, "-B", str(Path(ipa.__file__)), *self.args],
                                capture_output=True, timeout=30)
        self.assertEqual(status.returncode, 1)
        self.assertEqual(json.loads(status.stdout), {"status": "rejected", "code": "protected_material"})
        self.assertNotIn(secret.encode(), status.stdout + status.stderr)
        self.assertEqual(self.candidate.read_bytes(), before)
        self.assertEqual(list(self.scratch.iterdir()), [])

    def test_loose_symlink_and_scratch_inside_candidate_fail_closed(self):
        self.candidate = self.directory / APP
        self.candidate.mkdir()
        (self.candidate / "alias.txt").symlink_to(self.manifest_path)
        self.rejected("unsafe_file_type")
        self.scratch = self.candidate / "scratch"
        self.scratch.mkdir()
        self.rejected("unsafe_candidate_path")


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[1] == "create-fixture":
        print(json.dumps(fixture(Path(sys.argv[2]), sys.argv[3])))
    else:
        unittest.main()
