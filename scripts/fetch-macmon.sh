#!/bin/sh
# Downloads macmon, which reads temperatures, fans and power, into vendor/. The checksum is pinned, so what is built is
# always what was tested. Without it Bullpen still works, and leaves those readings out.
set -eu
version=0.13.0
sum=e63335d335973f3651f8aeea5192a97dcc1199bbb035f0d87b5173badebdf44d
name=macmon-v$version-aarch64-apple-darwin.tar.gz
folder=$(cd "$(dirname "$0")/.." && pwd)/vendor/macmon-$version

[ -x "$folder/macmon" ] && exit 0
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
curl --fail --silent --show-error --location --output "$work/$name" \
    "https://github.com/vladkens/macmon/releases/download/v$version/$name"
found=$(shasum -a 256 "$work/$name" | cut -d' ' -f1)
if [ "$found" != "$sum" ]; then
    echo "macmon $version has another checksum than expected, so it isn't used: $found" >&2
    exit 1
fi
mkdir "$work/files"
tar -xzf "$work/$name" -C "$work/files"
mkdir -p "$folder"
find "$work/files" -type f \( -name macmon -o -iname 'license*' \) -exec cp {} "$folder/" \;
[ -x "$folder/macmon" ] || { echo "macmon isn't in the download" >&2; exit 1; }
echo "macmon $version is in $folder"
