#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

# Only include this build, even if dist contains older local releases.
version="$(plutil -extract CFBundleShortVersionString raw dist/Cascanto.app/Contents/Info.plist)"
image="Cascanto-$version.dmg"
work="$(mktemp -d .build/appcast.XXXXXX)"
trap 'rm -rf "$work"' EXIT
cp "dist/$image" "$work/"
prefix="https://github.com/OrigamiDream/Cascanto/releases/download/v$version/"
tool=.build/Xcode/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_appcast
case "${1:-}" in
    "") key=(--account org.cascanto.app) ;;
    --stdin) key=(--ed-key-file -) ;;
    *) echo "Usage: ./build-appcast.sh [--stdin]" >&2; exit 2 ;;
esac
"$tool" "${key[@]}" --download-url-prefix "$prefix" "$work"

# A mismatched signing key can leave an enclosure unsigned with only a warning.
feed="$work/appcast.xml"
grep -Fq "url=\"$prefix$image\"" "$feed"
grep -Fq 'sparkle:edSignature="' "$feed"
grep -Fq '<!-- sparkle-signatures:' "$feed"
mv "$feed" dist/appcast.xml
