#!/usr/bin/env bash
set -euo pipefail

# Pack an archive's debug symbols, refusing symbols that do not match the app.
#
# A crash or hang report from a shipped build is unreadable without the dSYM
# of that exact build, and a rebuild never has the same UUIDs. release.yml
# attaches the zip to the GitHub release.
#
# To read a report: unzip, then
#   atos -arch arm64 -o Blackbird.app.dSYM/Contents/Resources/DWARF/Blackbird \
#        -l <load address> <frame address>
#
# Usage: scripts/package-dsyms.sh <Blackbird.xcarchive> <Blackbird.app> <out.zip>

if [[ $# -ne 3 ]]; then
    echo "Usage: $0 <xcarchive> <app> <out.zip>" >&2
    exit 2
fi

DSYMS="$1/dSYMs"
BINARY="$2/Contents/MacOS/Blackbird"
OUT="$3"
APP_DSYM="$DSYMS/Blackbird.app.dSYM"

fail() {
    echo "!! package-dsyms.sh: $1" >&2
    exit 1
}

rm -f "$OUT"
[[ -f "$BINARY" ]] || fail "no app binary at $BINARY"
[[ -d "$APP_DSYM" ]] || fail "no Blackbird.app.dSYM in $DSYMS (DEBUG_INFORMATION_FORMAT must be dwarf-with-dsym)"

uuids_of() {
    local out
    out="$(dwarfdump --uuid "$1")" || return 1
    awk '/^UUID: / {print $2}' <<<"$out"
}

BINARY_UUIDS="$(uuids_of "$BINARY")" || fail "dwarfdump failed on $BINARY"
[[ -n "$BINARY_UUIDS" ]] || fail "dwarfdump found no UUID in $BINARY"
DSYM_UUIDS="$(uuids_of "$APP_DSYM")" || fail "dwarfdump failed on $APP_DSYM"

while IFS= read -r uuid; do
    grep -Fxq "$uuid" <<<"$DSYM_UUIDS" || fail "symbols for $uuid are missing from $APP_DSYM"
done <<<"$BINARY_UUIDS"

# Packed under a temporary name so a failed ditto never leaves a partial zip.
PARTIAL="$OUT.partial"
rm -f "$PARTIAL"
trap 'rm -f "$PARTIAL"' EXIT
ditto -c -k --norsrc "$DSYMS" "$PARTIAL"
mv "$PARTIAL" "$OUT"
echo "    symbols match the app: $(tr '\n' ' ' <<<"$BINARY_UUIDS")"
