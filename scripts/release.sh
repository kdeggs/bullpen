#!/bin/sh
# Builds a release: one app with the command and the service in it, as a zip file that an installed Bullpen can update to.
#
#   scripts/release.sh <folder> [certificate]
#
# Without a certificate it is only signed for this Mac, and no installed Bullpen accepts it. Apple's check is a step of
# its own, after this.
set -eu
cd "$(dirname "$0")/.."
[ $# -ge 1 ] || { sed -n '2,7s/^# \{0,1\}//p' "$0"; exit 2; }
mkdir -p "$1"
out=$(cd "$1" && pwd)
identity=${2:--}
version=$(sed -n 's/.*public static let version = "\(.*\)"/\1/p' Sources/BullpenProtocol/ProtocolVersion.swift)
[ -n "$version" ] || { echo "The version isn't in ProtocolVersion.swift" >&2; exit 1; }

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

rm -f "$out/Bullpen-$version.zip"
ditto -c -k --norsrc --keepParent "$app" "$out/Bullpen-$version.zip"
echo "Built $out/Bullpen-$version.zip"
