"""Reproduce the selected engine and the separate bounded M04 synthetic artifact."""
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import sys
import tarfile
import tomllib


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def read(path):
    return json.loads(path.read_bytes())


def command(args, **kwargs):
    return subprocess.check_output(args, text=True, **kwargs).strip()


def compiler_profile(compiler, input_profile, provenance, approved_channel):
    require(digest(compiler) == input_profile["rustcSHA256"], "Pinned Rust executable did not match")
    version = command([compiler, "-vV"])
    require("release: 1.99.0" in version and f"commit-hash: {input_profile['revision']}" in version,
            "Rust version or revision did not match")
    sysroot = Path(command([compiler, "--print", "sysroot"]))
    channel = sysroot / "lib/rustlib/multirust-channel-manifest.toml"
    require(digest(approved_channel) == provenance["channelManifestSHA"], "Approved Rust distribution manifest did not match")
    require(tomllib.loads(channel.read_text()) == tomllib.loads(approved_channel.read_text()),
            "Installed Rust distribution manifest differs from the approved channel")
    for relative, expected in provenance["runtimeLibraries"].items():
        require(digest(sysroot / relative) == expected, f"Pinned runtime input did not match: {relative}")
    xcode = command(["xcodebuild", "-version"])
    require(xcode.splitlines() == ["Xcode 27.3", "Build version 27C47"], "Approved Xcode required")
    return sysroot, version, xcode


def stage_sources(archive_path, output, manifest, selected):
    require(digest(archive_path) == manifest["selectionArchiveSHA256"], "Selection evidence did not match")
    with tarfile.open(archive_path) as archive:
        provenance = json.load(archive.extractfile("evidence/rust-provenance.json"))
        members = [member for member in archive.getmembers() if member.name.startswith("artifacts/source/")]
        for member in members:
            relative = PurePosixPath(member.name)
            require(member.isfile() and not relative.is_absolute() and ".." not in relative.parts,
                    "Unexpected selected source entry")
        archive.extractall(path=output, members=members, filter="data")
    sources = output / "artifacts/source"
    for component in selected["components"]:
        name, version = component["name"], component["version"]
        crate = sources / f"{name}.crate"
        git = sources / f"{name}-git.tgz"
        require(digest(crate) == component["registrySHA256"] and digest(git) == component["gitArchiveSHA256"],
                f"Pinned source archives did not match: {name}")
        with tarfile.open(crate) as archive:
            members = archive.getmembers()
            require(all(member.isfile() or member.isdir() for member in members), "Unexpected crate entry")
            archive.extractall(path=output, members=members, filter="data")
        crate_dir = output / f"{name}-{version}"
        for relative, expected in component["packageFileSHA256"].items():
            require(digest(crate_dir / relative) == expected, f"Pinned package input did not match: {name}/{relative}")
    return provenance


def build_target(output, sdk, target, compiler, sysroot, selected):
    build = output / sdk
    build.mkdir()
    sdkroot = command(["xcrun", "--sdk", sdk, "--show-sdk-path"])
    env = {**os.environ, "SDKROOT": sdkroot, "ZERO_AR_DATE": "1", "MACOSX_DEPLOYMENT_TARGET": "14.0",
           "IPHONEOS_DEPLOYMENT_TARGET": "15.0"}
    profile_root = sysroot.parent.parent
    rust = [str(compiler), *selected["profile"]["flags"], "--target", target["rust"],
            "--remap-path-prefix", f"{output}=/byStore/M04",
            "--remap-path-prefix", f"{profile_root}=/byStore/rust",
            "--out-dir", sdk, "-L", f"dependency={sdk}"]
    for component in selected["components"]:
        name, version = component["name"], component["version"]
        crate = name.replace("-", "_")
        features = [f'feature="{name}"' for name in component["features"]]
        flags = [value for feature in features for value in ("--cfg", feature)]
        extern = (["--extern", f"rsemu_core={sdk}/librsemu_core.rlib",
                   "--extern", f"rsemu_float={sdk}/librsemu_float.rlib"] if crate == "rsemu_cpu_arm" else [])
        subprocess.run([*rust, "--crate-type", "rlib", *flags, "--crate-name", crate, *extern,
                        f"{name}-{version}/src/lib.rs"], cwd=output, env={**env, "CARGO_PKG_VERSION": version}, check=True)
        library = f"{sdk}/lib{crate}.rlib"
        require(digest(output / library) == selected["selectionEvidence"]["rlibSHA256"][library],
                f"Selected dependency did not reproduce exactly: {library}")
    subprocess.run([*rust, "-Dwarnings", "--crate-type", "staticlib", "--crate-name", "bystore_m04_engine",
                    "--extern", f"rsemu_core={sdk}/librsemu_core.rlib",
                    "--extern", f"rsemu_cpu_arm={sdk}/librsemu_cpu_arm.rlib", "LocalEngine.rs"],
                   cwd=output, env=env, check=True)
    subprocess.run(["xcrun", "--sdk", sdk, "clang", "-target", target["clang"], "-isysroot", sdkroot,
                    "-std=c17", "-Wall", "-Wextra", "-Werror", "-Werror=unguarded-availability", "-O2",
                    "-I", ".", "LocalEngineTests.c", f"{sdk}/libbystore_m04_engine.a",
                    f"-Wl,-dead_strip,-oso_prefix,{output}/", "-o", f"{sdk}/engine-tests"],
                   cwd=output, env=env, check=True)
    probe = build / "engine-tests"
    macho = command(["xcrun", "vtool", "-show-build", probe])
    matches = re.findall(r"^\s*platform\s+(\S+)\s*\n\s*minos\s+(\S+)", macho, re.M)
    require(matches == [(target["platform"], target["minimum"])], f"Incorrect target metadata: {sdk}")
    linkage = command(["xcrun", "otool", "-L", probe])
    # The pinned Rust compiler embeds LLVM bitcode newer than Xcode's archive
    # reader. Read the actual Mach-O symbols and the separate archive member table.
    symbols = command(["xcrun", "nm", "-gU", probe])
    members = command(["xcrun", "ar", "-t", build / "libbystore_m04_engine.a"])
    require(all(re.search(rf"\b_bystore_m04_{name}$", symbols, re.M)
                for name in ("run", "control_init", "control_signal", "control_is_running")), "Incomplete C ABI")
    require(not re.search(r"unicorn|anisette_core|libCoreADI|libstoreservicescore|cranelift|rsemu_lift",
                          linkage + symbols + members, re.I), "An unselected implementation entered the artifact")
    return {
        "target": target,
        "appleSDK": command(["xcrun", "--sdk", sdk, "--show-sdk-version"]),
        "linkage": linkage.splitlines()[1:],
        "linkedSymbolsSHA256": hashlib.sha256(symbols.encode()).hexdigest(),
        "archiveMembers": members.splitlines(),
        "sha256": {p.name: digest(p) for p in sorted(build.iterdir()) if p.is_file()},
    }


def main():
    archive, compiler = (Path(arg).resolve(strict=True) for arg in sys.argv[1:3])
    output = Path(sys.argv[3]).absolute()
    require(not output.exists() and not output.is_symlink() and output.parent.is_dir(), "A new output directory is required")
    output = output.parent.resolve(strict=True) / output.name
    output.mkdir(mode=0o700, exist_ok=False)
    build_dir = Path(__file__).resolve().parent
    checkout = build_dir.parent
    manifest = read(build_dir / "LocalEngineManifest.json")
    selected = read(build_dir / manifest["selection"])
    provenance = stage_sources(archive, output, manifest, selected)
    sysroot, compiler_version, xcode = compiler_profile(
        compiler, selected["profile"], provenance, output / "artifacts/source/rust-1.99.0/channel.toml")
    inputs = [checkout / "Sources/LocalEngine.rs", checkout / "Sources/ByStoreM04Engine.h",
              checkout / "Tests/LocalEngineTests.c"]
    for path in inputs:
        shutil.copyfile(path, output / path.name)
    results = {}
    for sdk, target in manifest["targets"].items():
        results[sdk] = build_target(output, sdk, target, compiler, sysroot, selected)
    evidence = {
        "abi": manifest["abi"],
        "limits": manifest["limits"],
        "compiler": compiler_version,
        "xcode": xcode,
        "selectionSHA256": digest(build_dir / manifest["selection"]),
        "licenseInputs": {p.relative_to(output).as_posix(): digest(p) for p in sorted((output / "artifacts/source").rglob("*"))
                          if p.is_file()},
        "sourceSHA256": {p.relative_to(checkout).as_posix(): digest(output / p.name) for p in inputs},
        "targets": results,
    }
    (output / "EngineBuild.json").write_text(json.dumps(evidence, indent=2, sort_keys=True) + "\n")


if __name__ == "__main__":
    main()
