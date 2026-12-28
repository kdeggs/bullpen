#!/bin/sh
# Fails if a file Git would publish holds a secret, a home folder path or a private name.
# Put your own words, one per line, in .private-names. Git ignores that file.
set -eu
cd "$(dirname "$0")/.."

files=$(mktemp)
trap 'rm -f "$files"' EXIT
git ls-files -z --cached --others --exclude-standard >"$files"
status=0

scan() { # label, grep arguments...
    label=$1
    shift
    if xargs -0 grep -nIH "$@" <"$files" 2>/dev/null | grep -v '^scripts/check-private.sh:'; then
        echo "error: found $label" >&2
        status=1
    fi
}

scan "a home folder path" -E '/Users/[A-Za-z0-9._-]+/'
scan "something that looks like a secret" -E \
    '(gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,}|sk-[A-Za-z0-9_-]{24,}|AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY-----)'
if [ -s .private-names ]; then
    scan "a private name" -iwF -f .private-names
    clean="No secrets, home folder paths or private names found."
else
    clean="No secrets or home folder paths found. Private names weren't checked, because .private-names is missing or empty."
fi

[ "$status" -eq 0 ] && echo "$clean"
exit "$status"
