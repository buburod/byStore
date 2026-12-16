#!/bin/bash
set -euo pipefail

OPENSSL_VERSION=3.5.10
OPENSSL_COMMIT=938b2b47eb2a7c2d12fd0f23aa14b560249883ca
OPENSSL_ARCHIVE_SHA256=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
OPENSSL_SIGNATURE_SHA256=4e5d2a47208b18db1859b1c612bdb09b57a53c2941b643ace215081a0582798d
OPENSSL_PRIMARY_FINGERPRINT=B146647E45A7B33947AB226B2A2C87D161692D40

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TASK_TMP=${BYSTORE_TASK_TMP_ROOT:?Set BYSTORE_TASK_TMP_ROOT to external task storage}
BUILD_ROOT=${BYSTORE_OPENSSL_BUILD_ROOT:-"$TASK_TMP/bystore-openssl-$OPENSSL_VERSION-build"}
VENDOR=${BYSTORE_OPENSSL_VENDOR_ROOT:-"$ROOT/Packages/ByStoreInfrastructure/Vendor/OpenSSL"}
ARCHIVE=${BYSTORE_OPENSSL_SOURCE_ARCHIVE:-"$TASK_TMP/openssl-$OPENSSL_VERSION.tar.gz"}
SIGNATURE="$ARCHIVE.asc"
PUBLIC_KEYS=${BYSTORE_OPENSSL_PUBLIC_KEYS:-"$TASK_TMP/openssl-pubkeys.asc"}

if [[ "$(uname -s)" != Darwin ]]; then
    echo "OpenSSL XCFramework build requires macOS and Xcode" >&2
    exit 2
fi
if [[ -e "$BUILD_ROOT" ]]; then
    echo "Build root already exists; preserve it and select a fresh BYSTORE_OPENSSL_BUILD_ROOT: $BUILD_ROOT" >&2
    exit 2
fi
if [[ -e "$VENDOR/libcrypto.xcframework" || -e "$VENDOR/LICENSE.txt" ]]; then
    echo "Vendor output already exists; preserve it and select a fresh BYSTORE_OPENSSL_VENDOR_ROOT: $VENDOR" >&2
    exit 2
fi
mkdir -p "$BUILD_ROOT" "$VENDOR"

if [[ ! -f "$ARCHIVE" ]]; then
    curl --fail --location --output "$ARCHIVE" "https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL_VERSION/openssl-$OPENSSL_VERSION.tar.gz"
fi
if [[ ! -f "$SIGNATURE" ]]; then
    curl --fail --location --output "$SIGNATURE" "https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL_VERSION/openssl-$OPENSSL_VERSION.tar.gz.asc"
fi
if [[ ! -f "$PUBLIC_KEYS" ]]; then
    curl --fail --location --output "$PUBLIC_KEYS" "https://mirror.openssl-library.org/source/pubkeys.asc"
fi
echo "$OPENSSL_ARCHIVE_SHA256  $ARCHIVE" | shasum -a 256 -c -
echo "$OPENSSL_SIGNATURE_SHA256  $SIGNATURE" | shasum -a 256 -c -

GNUPGHOME="$BUILD_ROOT/gnupg"
mkdir -m 700 "$GNUPGHOME"
export GNUPGHOME
gpg --batch --import "$PUBLIC_KEYS" >/dev/null
VERIFY_STATUS=$(gpg --batch --status-fd 1 --verify "$SIGNATURE" "$ARCHIVE" 2>&1)
printf '%s\n' "$VERIFY_STATUS" | rg -q "^\[GNUPG:\] VALIDSIG [0-9A-F]+ .* $OPENSSL_PRIMARY_FINGERPRINT$" || {
    echo "OpenSSL signature is not anchored to the approved primary fingerprint" >&2
    exit 1
}

mkdir "$BUILD_ROOT/source"
tar -xzf "$ARCHIVE" -C "$BUILD_ROOT/source" --strip-components=1
grep -q "^MAJOR=3$" "$BUILD_ROOT/source/VERSION.dat"
grep -q "^MINOR=5$" "$BUILD_ROOT/source/VERSION.dat"
grep -q "^PATCH=10$" "$BUILD_ROOT/source/VERSION.dat"

validate_minimum_target() {
    local library="$1" platform="$2" minimum="$3" name="$4"
    local object="$BUILD_ROOT/$name/target-check.o"
    local member info expected_platform

    if [[ "$platform" == "ios" ]]; then
        expected_platform="IOS"
    elif [[ "$platform" == "ios-simulator" ]]; then
        expected_platform="IOSSIMULATOR"
    else
        expected_platform="MACOS"
    fi

    # Universal archives must be thinned before ar can inspect their members.
    if [[ "$name" == *universal* ]]; then
        echo "Minimum-target verification must use the single-architecture source archives" >&2
        exit 1
    fi
    # Read the complete archive table: early awk exit would SIGPIPE ar under pipefail.
    member=$(ar -t "$library" | awk '/\.o$/ && member == "" { member = $0 } END { print member }')
    [[ -n "$member" ]]
    ar -p "$library" "$member" > "$object"
    info=$(xcrun vtool -show-build "$object")
    printf '%s\n' "$info" | rg -q "platform $expected_platform"
    printf '%s\n' "$info" | rg -q "minos $minimum([.]0)?([[:space:]]|$)" || {
        printf 'Unexpected %s minimum deployment target in %s:\n%s\n' "$minimum" "$name" "$info" >&2
        exit 1
    }
}

build_slice() {
    local name="$1" target="$2" platform="$3" minimum_flag="$4" minimum="$5"
    local src="$BUILD_ROOT/$name/src" prefix="$BUILD_ROOT/$name/install"
    mkdir -p "$src"
    ditto "$BUILD_ROOT/source" "$src"
    local log="$BUILD_ROOT/$name-build.log"
    if ! (
        cd "$src"
        export CFLAGS="${CFLAGS:-} $minimum_flag"
        ./Configure "$target" no-shared no-module no-engine no-apps no-tests enable-legacy \
            --prefix="$prefix" --openssldir="$prefix/ssl"
        make -j"$(sysctl -n hw.ncpu)"
        make install_dev
    ) > "$log" 2>&1; then
        tail -n 120 "$log" >&2
        exit 1
    fi
    local library="$prefix/lib/libcrypto.a"
    [[ -s "$library" ]]
    validate_minimum_target "$library" "$platform" "$minimum" "$name"
    cat > "$prefix/include/module.modulemap" <<'MODULEMAP'
module OpenSSLCrypto [system] {
    umbrella "openssl"
    export *
    module * { export * }
}
MODULEMAP
    if nm -g "$library" | rg '_?ossl_legacy_provider_init' >/dev/null; then
        :
    else
        echo "$name does not contain the built-in legacy provider" >&2
        exit 1
    fi
    printf '%s\t%s\t%s\n' "$name" "$target" "$platform" >> "$BUILD_ROOT/slices.tsv"
}

build_slice ios-device ios64-xcrun ios -miphoneos-version-min=15.0 15.0
build_slice ios-simulator-arm64 iossimulator-arm64-xcrun ios-simulator -mios-simulator-version-min=15.0 15.0
build_slice ios-simulator-x86_64 iossimulator-x86_64-xcrun ios-simulator -mios-simulator-version-min=15.0 15.0
build_slice macos-arm64 darwin64-arm64-cc macos -mmacosx-version-min=14.0 14.0
build_slice macos-x86_64 darwin64-x86_64-cc macos -mmacosx-version-min=14.0 14.0

make_universal_slice() {
    local name="$1" first="$2" second="$3"
    local prefix="$BUILD_ROOT/$name/install"
    mkdir -p "$prefix/lib" "$prefix/include"
    ditto "$BUILD_ROOT/$first/install/include" "$prefix/include"
    lipo -create \
        "$BUILD_ROOT/$first/install/lib/libcrypto.a" \
        "$BUILD_ROOT/$second/install/lib/libcrypto.a" \
        -output "$prefix/lib/libcrypto.a"
    local architectures
    architectures=$(lipo -archs "$prefix/lib/libcrypto.a")
    [[ "$architectures" == *arm64* && "$architectures" == *x86_64* ]]
}

make_universal_slice ios-simulator-universal ios-simulator-arm64 ios-simulator-x86_64
make_universal_slice macos-universal macos-arm64 macos-x86_64

ARGS=(
    -library "$BUILD_ROOT/ios-device/install/lib/libcrypto.a" -headers "$BUILD_ROOT/ios-device/install/include"
    -library "$BUILD_ROOT/ios-simulator-universal/install/lib/libcrypto.a" -headers "$BUILD_ROOT/ios-simulator-universal/install/include"
    -library "$BUILD_ROOT/macos-universal/install/lib/libcrypto.a" -headers "$BUILD_ROOT/macos-universal/install/include"
)
xcodebuild -create-xcframework "${ARGS[@]}" -output "$VENDOR/libcrypto.xcframework"

cp "$BUILD_ROOT/source/LICENSE.txt" "$VENDOR/LICENSE.txt"
find "$VENDOR/libcrypto.xcframework" -name libcrypto.a -print0 | xargs -0 shasum -a 256 > "$BUILD_ROOT/archive-hashes.txt"
if find "$VENDOR/libcrypto.xcframework" -name 'libssl.a' -o -name 'libssl.dylib' | grep -q .; then
    echo "Unexpected libssl payload in shipped XCFramework" >&2
    exit 1
fi
echo "Built OpenSSL $OPENSSL_VERSION from commit $OPENSSL_COMMIT; static libcrypto only."
