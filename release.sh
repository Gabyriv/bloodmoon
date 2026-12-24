#!/bin/bash
# Build from this checkout, without linking against Homebrew bottles.
set -euo pipefail
cd "$(dirname "$0")"
root=$PWD
identity=-
profile=
usage() {
    echo 'Usage: ./release.sh [--sign "Developer ID Application: …" [--notarize KEYCHAIN_PROFILE]]'
}

while (( $# )); do
    case "$1" in
        --sign) identity=${2:?Missing signing identity}; shift 2 ;;
        --notarize) profile=${2:?Missing notarytool Keychain profile}; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done
if [[ $(uname -s) != Darwin || $(uname -m) != arm64 ]]; then
    echo "Build on an Apple Silicon Mac." >&2
    exit 1
fi

# Ad hoc builds have no team ID for library validation. Only Developer ID
# builds are eligible for the notarization path, with hardened runtime.
sign=(--timestamp=none --sign -)
suffix=-local
if [[ $identity != - ]]; then
    identities=$(security find-identity -v -p codesigning)
    if [[ $identity != "Developer ID Application: "* ]] ||
       ! grep -Fq "\"$identity\"" <<<"$identities"; then
        echo "Supply the exact name of an installed Developer ID Application identity." >&2
        exit 1
    fi
    sign=(--timestamp --options runtime --sign "$identity")
    suffix=-signed
elif [[ -n $profile ]]; then
    echo "Notarization requires --sign with a Developer ID Application identity." >&2
    exit 2
fi

export BLOOD CMAKE SDKROOT
BLOOD=$(command -v "${BLOOD:-blood}") || { echo "Missing Blood compiler." >&2; exit 1; }
BLOOD=$(realpath "$BLOOD")
for notice in LICENSE THIRD-PARTY-NOTICES.md UNICODE-LICENSE.txt; do
    if [[ ! -f $(dirname "$BLOOD")/$notice ]]; then
        echo "Keep the Blood 0.0.22 toolchain intact. Missing $notice beside the compiler." >&2
        exit 1
    fi
done
CMAKE=$(command -v "${CMAKE:-cmake}") || { echo "Missing CMake." >&2; exit 1; }
CMAKE=$(realpath "$CMAKE")
SDKROOT=$(xcrun --sdk macosx --show-sdk-path)
export MACOSX_DEPLOYMENT_TARGET=15.0
for tool in python3 meson ninja openssl; do
    command -v "$tool" >/dev/null || { echo "Missing build tool: $tool" >&2; exit 1; }
done
[[ -f vendor/moonlight-common-c/enet/LICENSE && -f vendor/moonlight-common-c/nanors/LICENSE ]] ||
    { echo "Initialize the recursive submodules first." >&2; exit 1; }

work=$(mktemp -d "${TMPDIR:-/tmp}/bloodmoon-release.XXXXXXXX")
mounted=
modern=
if diskutil image create from --help >/dev/null 2>&1; then modern=yes; fi
detach_image() {
    if [[ -n $modern ]]; then diskutil eject "$work/mounted"
    else hdiutil detach "$work/mounted"; fi
}
cleanup() {
    if [[ -n $mounted ]]; then detach_image || return 1; fi
    rm -rf "$work"
}
trap cleanup EXIT
mkdir "$work/project" "$work/image" "$work/mounted"
(
    cd "$work"
    bash "$root/scripts/release-deps.sh" "$root/.build/downloads"
)
# A separate build directory avoids stale CMake paths and keeps the normal
# development app intact. Only the native bridge and pinned core link here.
cp -R native src tests package.blood probe.sh "$work/project/"
ln -s "$root/vendor" "$work/project/vendor"
(
    cd "$work/project"
    export OPENSSL_ROOT_DIR="$work/sdk" CURL_ROOT_DIR="$work/sdk"
    export OPUS_ROOT_DIR="$work/sdk" DAV1D_ROOT_DIR="$work/sdk"
    ./probe.sh
    "$BLOOD" test --release
    python3 tests/host.py
)
app="$work/image/Bloodmoon.app"
ditto "$work/project/.build/Bloodmoon.app" "$app"
# The development signature covers the original load commands.
codesign --remove-signature "$app"
python3 scripts/bundle.py "$app" "$work/sdk" "$BLOOD"
for library in "$app"/Contents/Frameworks/*.dylib; do
    codesign --force "${sign[@]}" "$library"
done
codesign --force "${sign[@]}" "$app"
codesign --verify --deep --strict "$app"
version=$(plutil -extract CFBundleShortVersionString raw -o - "$app/Contents/Info.plist")
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]

notarize() {
    xcrun notarytool submit "$1" --keychain-profile "$profile" --wait --output-format plist >"$work/result.plist"
    if [[ $(plutil -extract status raw -o - "$work/result.plist") != Accepted ]]; then
        plutil -p "$work/result.plist" >&2
        return 1
    fi
    xcrun stapler staple "$2"
    xcrun stapler validate "$2"
}

# Both the copied app and the disk image should carry an offline ticket.
if [[ -n $profile ]]; then
    ditto -c -k --keepParent "$app" "$work/app.zip"
    notarize "$work/app.zip" "$app"
    spctl --assess --type execute "$app"
    suffix=
fi
ln -s /Applications "$work/image/Applications"
name="Bloodmoon-$version-arm64$suffix.dmg"
image="$work/$name"
if [[ -n $modern ]]; then
    diskutil image create from --format UDZO --volumeName Bloodmoon "$work/image" "$image"
else
    hdiutil create -fs HFS+ -format UDZO -volname Bloodmoon -srcfolder "$work/image" "$image"
fi
if [[ $identity != - ]]; then
    codesign --timestamp --sign "$identity" "$image"
    codesign --verify --strict "$image"
fi
if [[ -n $profile ]]; then
    notarize "$image" "$image"
    spctl --assess --type open --context context:primary-signature "$image"
fi

# Test the exact image with both the build libraries and Homebrew off the path.
mv "$work/sdk" "$work/unused"
hdiutil verify "$image"
if [[ -n $modern ]]; then
    diskutil image attach --readOnly --nobrowse --mountPoint "$work/mounted" "$image"
else
    hdiutil attach -readonly -nobrowse -mountpoint "$work/mounted" "$image"
fi
mounted=yes
copy="$work/mounted/Bloodmoon.app"
codesign --verify --deep --strict "$copy"
env -i HOME="$HOME" TMPDIR="$work" PATH=/usr/bin:/bin "$copy/Contents/MacOS/Bloodmoon" probe
detach_image
mounted=
mkdir -p .build/distribution
mv "$image" ".build/distribution/$name"
(cd .build/distribution && shasum -a 256 "$name" > "$name.sha256")
echo "Verified .build/distribution/$name"
