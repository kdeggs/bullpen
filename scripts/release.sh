#!/bin/sh
# Builds a release: one app with the command and the service in it, as a zip file that an installed Bullpen can update to.
#
#   scripts/release.sh <folder> [certificate] [profile]
#
# Without a certificate it is only signed for this Mac, and no installed Bullpen accepts it. With a profile, which
# `xcrun notarytool store-credentials` keeps in the keychain, Apple checks it. See docs/releasing.md.
set -eu
cd "$(dirname "$0")/.."
[ $# -ge 1 ] || { sed -n '2,7s/^# \{0,1\}//p' "$0"; exit 2; }
mkdir -p "$1"
out=$(cd "$1" && pwd)
identity=${2:--}
version=$(sed -n 's/.*public static let version = "\(.*\)"/\1/p' Sources/BullpenProtocol/ProtocolVersion.swift)
[ -n "$version" ] || { echo "The version isn't in ProtocolVersion.swift" >&2; exit 1; }
zip=$out/Bullpen-$version.zip
# An older one would look like the result if anything fails from here on.
rm -f "$zip"
# The tag on GitHub has to name the files that this was built from.
commit=$(git rev-parse HEAD)
if [ "$identity" != - ] && [ -n "$(git status --porcelain)" ]; then
    echo "Commit the changes first. A signed release is built from a commit" >&2
    exit 1
fi

# Only a debug build reads releases from a test. So a certificate and a debug build never come together by accident.
configuration=release
[ "${BULLPEN_TEST_RELEASE-}" != yes ] || { configuration=debug; echo "This is a release for tests. Don't publish it"; }

make macmon app
${NICE-nice -n 15} xcrun swift build -c "$configuration" -j "${JOBS:-4}" --product bullpen
${NICE-nice -n 15} xcrun swift build -c "$configuration" -j "${JOBS:-4}" --product bullpend
built=$(xcrun swift build -c "$configuration" --show-bin-path)

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
app=$work/Bullpen.app
cp -R .build/app/Build/Products/Release/Bullpen.app "$app"
shown=$(defaults read "$app/Contents/Info" CFBundleShortVersionString)
[ "$shown" = "$version" ] || { echo "The app says it is version $shown, and the service $version" >&2; exit 1; }
mkdir -p "$app/Contents/Helpers"
cp "$built/bullpen" "$built/bullpend" "$app/Contents/Helpers/"
cp "$(ls vendor/macmon-*/macmon | tail -1)" "$app/Contents/Helpers/macmon"

# Whoever gets a copy of macmon gets its license, too.
cp LICENSE THIRD-PARTY-NOTICES.md "$app/Contents/Resources/"

# Debug information names the folders of whoever built it. The function names in crash reports stay.
for program in MacOS/Bullpen Helpers/bullpen Helpers/bullpend; do strip -S "$app/Contents/$program" 2>/dev/null; done
if grep -r -a -q -F "$HOME/" "$app"; then
    echo "The app has the path of your home folder in it:" >&2
    grep -r -a -l -F "$HOME/" "$app" >&2
    exit 1
fi

# From the inside out, because the signature of the app covers the ones in it. macOS knows the service by its name, so
# that one never changes. See decision 0005.
time=--timestamp
[ "$identity" != - ] || time=--timestamp=none
sign() { codesign --force --options runtime "$time" --sign "$identity" "$@"; }
sign "$app/Contents/Helpers/macmon"
sign --identifier dev.bullpen.command "$app/Contents/Helpers/bullpen"
sign --identifier dev.bullpen.service "$app/Contents/Helpers/bullpend"
sign "$app"
codesign --verify --deep --strict "$app"

pack() { rm -f "$work/app.zip"; ditto -c -k --norsrc --keepParent "$app" "$work/app.zip"; }
pack
if [ -n "${3-}" ]; then
    # Waits for the answer, usually a few minutes. The app then carries it with it, for a Mac without internet.
    xcrun notarytool submit "$work/app.zip" --keychain-profile "$3" --wait
    xcrun stapler staple "$app"
    codesign --verify --deep --strict "$app"
    spctl --assess --type execute --verbose=2 "$app"
    pack
fi
mv "$work/app.zip" "$zip"
echo "Built $zip from commit $commit"
shasum -a 256 "$zip"
