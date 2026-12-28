#!/bin/sh
# Installs the command and the service program for the current user. `bullpen service install` then starts the service.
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

echo "Installed bullpen in $prefix/bin"
case ":$PATH:" in
*":$prefix/bin:"*) ;;
*) echo "That folder isn't in your PATH yet. To add it:  echo 'export PATH=\"$prefix/bin:\$PATH\"' >> ~/.zshrc" ;;
esac
echo "Next, install or update the service:  \"$prefix/bin/bullpen\" service install"
