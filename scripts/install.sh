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
own=$prefix/libexec/bullpen
is_ours() { [ "$(defaults read "$1/Contents/Info" CFBundleIdentifier 2>/dev/null)" = dev.bullpen.app ]; }
if [ -e "$app" ] && ! is_ours "$app"; then
    echo "Another app is at $app, so the Bullpen app wasn't installed" >&2
    exit 1
fi
before=$(sed -n 1p "$own/app" 2>/dev/null || true)
folder=$(sed -n 2p "$own/app" 2>/dev/null || true)
if [ -n "$before" ] && [ "$before" != "$app" ]; then
    # There is one app, so the one in the other folder goes. Only an empty folder that was made for it goes with it.
    if is_ours "$before"; then rm -rf "$before"; fi
    [ "$folder" != "new folder" ] || rmdir "$(dirname "$before")" 2>/dev/null || true
    folder=
fi
[ -d "$apps" ] || folder="new folder"
# First where it will be, so that uninstalling finds it whatever happens in between. Everything unfinished stays in
# Bullpen's own folder.
printf '%s\n%s\n' "$app" "$folder" > "$own/app.record" && mv -f "$own/app.record" "$own/app"
mkdir -p "$apps"
rm -rf "$own/Bullpen.app.new" "$own/Bullpen.app.old"
cp -R dist/Bullpen.app "$own/Bullpen.app.new"
codesign --force --options runtime --sign "${identity:--}" --timestamp=none "$own/Bullpen.app.new" 2>"$own/app.sign" || {
    echo "macOS couldn't sign the app:" >&2
    cat "$own/app.sign" >&2
    rm -rf "$own/Bullpen.app.new" "$own/app.sign"
    exit 1
}
rm -f "$own/app.sign"
[ ! -e "$app" ] || mv "$app" "$own/Bullpen.app.old"
mv "$own/Bullpen.app.new" "$app"
rm -rf "$own/Bullpen.app.old"

echo "Installed bullpen in $prefix/bin, and the Mac app in $apps"
if pgrep -qf "^$app/Contents/MacOS/Bullpen"; then
    echo "The app is open in its old version. Quit it and open it again."
fi
case ":$PATH:" in
*":$prefix/bin:"*) ;;
*) echo "That folder isn't in your PATH yet. To add it:  echo 'export PATH=\"$prefix/bin:\$PATH\"' >> ~/.zshrc" ;;
esac
echo "Next, install or update the service:  \"$prefix/bin/bullpen\" service install"
