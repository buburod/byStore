#!/usr/bin/env python3
"""BST-VAL-0004. Inspect pinned inputs and rehearse a local static relink.

Run python3 scripts/lgpl.py on the pinned macOS host. Only the libcnary
fixture is built. No downloaded binaries, device code or distribution grants.
"""

import datetime
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[1]
C = ROOT / "ref/sources/libimobiledevice-xcframework"
PLIST = C / "Dependencies/libplist"
SSL = ROOT / "ref/sources/OpenSSL"
PINS = {
    C: "0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a",
    PLIST: "32428abacb909988e8e960a8845a6430b17b6a60",
    C / "Dependencies/libimobiledevice-glue": "da770a7687f35fbb981db4d7b47b1b032cd5c2c7",
    C / "Dependencies/libusbmuxd": "93eb168bf6b07472d17781328c21df0c60300524",
    SSL: "fdc9231384f37f053dffe058fd6dfc6c5072dae5",
}
LIBRARY = "LGPL-2.1-or-later"
TOOL = "GPL-2.0-or-later"
# ADR-025 and the matching-source policy. Release evidence is separate.
DELIVERY = {
    "source": "Publish matching modified sources, submodules, build scripts, headers, dates, licenses and notices alongside the exact binary, without charge or login.",
    "static": "Supply the other link inputs as rebuildable source or relocatable objects, the toolchain and exact link command. Verify a recipient rebuild with a modified library on each shipped slice.",
    "dynamic": "Prove the installed loader actually uses the recipient's interface-compatible replacement. Otherwise supply full relink inputs. A framework name alone is insufficient.",
    "channel": "Require terms permitting user modification and reverse engineering to debug modifications. Verify replacement, installation and signing with recipient-controlled credentials. Withhold delivery on conflict or missing proof.",
}


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def run(directory, *args):
    return subprocess.run(args, cwd=directory, check=True, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, timeout=60).stdout


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def pinned(directory, path):
    return run(directory, "git", "show", f"{PINS[directory]}:{path}")


def inventory():
    for directory, revision in PINS.items():
        require(run(directory, "git", "rev-parse", "HEAD").decode().strip() == revision, "revision mismatch")
        require(not run(directory, "git", "diff", "--name-only", "HEAD", "--"), "modified reference")
        if directory.parent == C / "Dependencies":
            require(run(C, "git", "rev-parse", "HEAD:Dependencies/" + directory.name).decode().strip() == revision,
                    "submodule mismatch")

    # Record the files' own notices. The optional merge recipe excludes ALL
    # tools, even tools with an LGPL header. No inference from the parent grant.
    units = {"library": {}, "excluded_tools": {}}
    for directory in PINS:
        if directory == SSL:
            continue
        paths = run(directory, "git", "ls-tree", "-r", "--name-only", "HEAD", "--",
                    "src", "common", "tools", "libcnary").decode().splitlines()
        for path in paths:
            if not path.endswith(".c"):
                continue
            header = pinned(directory, path)[:2048]
            if b"Lesser General Public" in header and b"version 2.1" in header and b"later version" in header:
                grant = LIBRARY
            elif b"GNU General Public License" in header and b"version 2 " in header and b"later version" in header:
                grant = TOOL
            elif directory == PLIST and path in ("src/jsmn.c", "src/time64.c") and b"Permission is hereby granted" in header:
                grant = "MIT"
            elif directory.name == "libimobiledevice-glue" and b"LibTomCrypt" in header and b"free for all purposes" in header:
                grant = "LicenseRef-LibTomCrypt"
            else:
                raise ValueError("unreviewed unit notice")
            role = "excluded_tools" if path.startswith("tools/") else "library"
            require(role == "excluded_tools" or grant != TOOL, "tool grant in library")
            units[role][(directory / path).relative_to(C).as_posix()] = grant
    require(units["library"].get("src/afc.c") == LIBRARY and
            units["library"].get("Dependencies/libplist/libcnary/node.c") == LIBRARY and
            units["excluded_tools"].get("tools/idevicesetlocation.c") == TOOL, "incomplete unit inventory")
    notices = {}
    for directory, names in (
        (C, ["COPYING.LESSER", "COPYING", "3rd_party/libsrp6a-sha512/LICENSE", "3rd_party/ed25519/LICENSE"]),
        (PLIST, ["COPYING.LESSER", "COPYING", "libcnary/COPYING"]),
        (C / "Dependencies/libusbmuxd", ["COPYING"]),
        (C / "Dependencies/libimobiledevice-glue", ["COPYING"]),
        (SSL, ["LICENSE.txt"]),
    ):
        for name in names:
            content = pinned(directory, name)
            require(content, "missing notice")
            notices[str((directory / name).relative_to(ROOT))] = hashlib.sha256(content).hexdigest()
    require(b"OPENSSL_VERSION=3.6.2\n" in pinned(SSL, "Makefile") and
            b"MARKETING_VERSION=3.6.2000\n" in pinned(SSL, "Makefile") and
            b"Apache License" in pinned(SSL, "LICENSE.txt"), "wrong OpenSSL version or notice")
    return {
        "pins": {str(p.relative_to(ROOT)): revision for p, revision in PINS.items()},
        "notices_sha256": notices, "units": units,
        "BIN-002": "Optional static libimobiledevice, libplist with libcnary, glue and libusbmuxd. Exclude tools. Check final member list.",
        "DEP-028": "LicenseRef-Stanford-SRP and incorporated terms. Retain all notices if linked.",
        "DEP-029": "Zlib. Preserve origin and notice and mark changes if linked.",
        "BIN-005": "Optional RPK dynamic OpenSSL 3.6.2 (wrapper 3.6.2000), Apache-2.0. Separate from test-only dependencies.",
        "BIN-009": "Checked-in variants and debug symbols are separate inputs. No substitution for BIN-005.",
        "DEP-052": "M06 static libcrypto 3.5.10, Apache-2.0. No optional libssl grant.",
    }


# A small, self-contained recipient kit. There is deliberately no dependency
# on the checkout, a prebuilt XCFramework or a signing identity in the recipe.
REBUILD = """#!/bin/sh
set -eu
xcrun --sdk macosx clang -Iinclude -c node.c node_list.c
xcrun --sdk macosx libtool -static -o libcnary.a node.o node_list.o
xcrun --sdk macosx clang client.o libcnary.a -o client
./client
"""
CLIENT = """#include <stdio.h>
#include "node.h"
int main(void) {
    node_t root = node_create(NULL, NULL);
    if (!root) return 1;
    node_destroy(root);
    puts("libcnary LGPL-2.1-or-later (see COPYING)");
    return 0;
}
"""


def trial(work):
    sender = work / "sender"
    sender.mkdir()
    (sender / "include").mkdir()
    for name in ("node.c", "node_list.c", "include/node.h", "include/node_list.h", "include/object.h", "COPYING"):
        (sender / name).write_bytes(pinned(PLIST, "libcnary/" + name))
    license_text = " ".join((sender / "COPYING").read_text().split())
    require("Version 2.1" in license_text and "reverse engineering" in license_text, "incorrect LGPL text")
    (sender / "client.c").write_text(CLIENT)
    (sender / "rebuild.sh").write_text(REBUILD)
    run(sender, "xcrun", "--sdk", "macosx", "clang", "-Iinclude", "-c", "client.c")
    inputs = {str(f.relative_to(sender)): sha(f) for f in sender.rglob("*") if f.is_file()}
    recipient = work / "recipient"
    shutil.copytree(sender, recipient)
    original = run(sender, "/bin/sh", "rebuild.sh")
    require(original == b"libcnary LGPL-2.1-or-later (see COPYING)\n", "original client failed")
    require(all(sha(recipient / path) == digest for path, digest in inputs.items()), "kit mismatch")
    # Change an invoked library function, preserving its interface and notices.
    source = recipient / "node.c"
    anchor = "node_t node_create(node_t parent, void* data)\n{"
    content = source.read_text()
    require(content.count(anchor) == 1, "unexpected library interface")
    date = datetime.datetime.now(datetime.timezone.utc).date()
    change = f'\n\t/* Recipient relink fixture modified {date} UTC */\n\tputs("replacement invoked");'
    source.write_text(content.replace(anchor, anchor + change))
    changed = run(recipient, "/bin/sh", "rebuild.sh")
    require(changed == b"replacement invoked\n" + original, "replacement was not executed")
    require(all(sha(recipient / path) == digest for path, digest in inputs.items() if path != "node.c"),
            "object, notice or other input changed")
    require(sha(sender / "libcnary.a") != sha(recipient / "libcnary.a"), "unchanged library")
    return {"scope": "libcnary static macOS fixture", "inputs_sha256": inputs,
            "original_archive": sha(sender / "libcnary.a"), "replacement_archive": sha(recipient / "libcnary.a"),
            "replacement_source": sha(source), "same_client_object": True, "recipe": REBUILD.splitlines(),
            "observations": changed.decode().splitlines()}


def main():
    try:
        report = inventory()
        with tempfile.TemporaryDirectory(prefix="bystore-lgpl-") as scratch:
            report["recipient"] = trial(Path(scratch))
        report.update(delivery=DELIVERY, distribution="pending", release_authorized=False)
    except (OSError, ValueError, subprocess.SubprocessError, KeyboardInterrupt):
        print("Local recipient verification incomplete.", file=sys.stderr)
        return 1
    print(json.dumps(report, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
