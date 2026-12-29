#!/bin/sh
# Installs the command, the service program and the Mac app for the current user. `bullpen service install` then starts the service.
set -eu
cd "$(dirname "$0")/.."
prefix=${PREFIX:-$HOME/.local}
built=$(xcrun swift build -c release --show-bin-path)
mkdir -p "$prefix/bin" "$prefix/libexec/bullpen"

# Signed with the same certificate and name each time, macOS keeps the folder access it was given. See decision 0005.
# Without a certificate, macOS asks again after each update.
identity=$(security find-identity -v -p codesigning | awk '/Developer ID Application|Apple Development/ {print $2; exit}')
[ -z "$identity" ] || echo "Signing with your certificate. If macOS asks for access to its key, choose Always Allow."

# A copy next to the old one, then a move: a program that is running is never written over.
put() {
    cp "$1" "$2.new"
    if [ -n "${3:-}" ]; then
        codesign --force --sign "${identity:--}" --identifier "$3" --timestamp=none "$2.new" 2>"$2.sign" || {
            echo "macOS couldn't sign $(basename "$2"):" >&2
            cat "$2.sign" >&2
            rm -f "$2.new" "$2.sign"
            exit 1
        }
        rm -f "$2.sign"
    fi
    mv -f "$2.new" "$2"
}
put "$built/bullpen" "$prefix/bin/bullpen" dev.bullpen.command
put "$built/bullpend" "$prefix/libexec/bullpen/bullpend" dev.bullpen.service
macmon=$(ls vendor/macmon-*/macmon 2>/dev/null | tail -1)
[ -z "$macmon" ] || put "$macmon" "$prefix/libexec/bullpen/macmon"

# The app goes where the Finder and Spotlight look for the apps of one account.
apps=${APPLICATIONS:-$HOME/Applications}
case "$apps" in /*) ;; *) apps=$PWD/$apps ;; esac
app=$apps/Bullpen.app
built_app=.build/app/Build/Products/Release/Bullpen.app
own=$prefix/libexec/bullpen
is_ours() { [ "$(defaults read "$1/Contents/Info" CFBundleIdentifier 2>/dev/null)" = dev.bullpen.app ]; }
if [ -e "$app" ] && ! is_ours "$app"; then
    echo "Another app is at $app, so the Bullpen app wasn't installed" >&2
    exit 1
fi
line() { sed -n "$1p" "$own/app" 2>/dev/null || true; }
keep() { printf '%s\n%s\n%s\n%s\n' "$app" "$folder" "$earlier" "$earlier_folder" > "$own/app.record" && mv -f "$own/app.record" "$own/app"; }
if [ "$(line 1)" = "$app" ]; then
    folder=$(line 2) earlier=$(line 3) earlier_folder=$(line 4)
else
    folder= earlier=$(line 1) earlier_folder=$(line 2)
fi
[ -d "$apps" ] || folder="new folder"
# First what will be where, so that uninstalling finds all of it whatever happens in between.
keep
mkdir -p "$apps"
# Beside its place, so that the last step is a rename and never a copy. Uninstalling knows these names.
new=$apps/.dev.bullpen.app.new old=$apps/.dev.bullpen.app.old
rm -rf "$new" "$old"
cp -R "$built_app" "$new"
codesign --force --options runtime --sign "${identity:--}" --timestamp=none "$new" 2>"$own/app.sign" || {
    echo "macOS couldn't sign the app:" >&2
    cat "$own/app.sign" >&2
    rm -rf "$new" "$own/app.sign"
    exit 1
}
rm -f "$own/app.sign"
[ ! -e "$app" ] || mv "$app" "$old"
mv "$new" "$app"
rm -rf "$old"
if [ -n "$earlier" ]; then
    # There is one app. Of its folder, only an empty one that was made for it goes too.
    if is_ours "$earlier"; then rm -rf "$earlier"; fi
    rm -rf "$(dirname "$earlier")/.dev.bullpen.app.new" "$(dirname "$earlier")/.dev.bullpen.app.old"
    [ "$earlier_folder" != "new folder" ] || rmdir "$(dirname "$earlier")" 2>/dev/null || true
    earlier= earlier_folder=
    keep
fi

echo "Installed bullpen in $prefix/bin, and the Mac app in $apps"
if ps -axo comm= | grep -qxF "$app/Contents/MacOS/Bullpen"; then
    echo "The app is open in its old version. Quit it and open it again."
fi
case ":$PATH:" in
*":$prefix/bin:"*) ;;
*) echo "That folder isn't in your PATH yet. To add it:  echo 'export PATH=\"$prefix/bin:\$PATH\"' >> ~/.zshrc" ;;
esac
echo "Next, install or update the service:  \"$prefix/bin/bullpen\" service install"
