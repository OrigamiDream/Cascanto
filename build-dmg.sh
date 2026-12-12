#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

./build-app.sh release
version="$(plutil -extract CFBundleShortVersionString raw dist/Cascanto.app/Contents/Info.plist)"
[[ "$version" == "${CASCANTO_VERSION:-$version}" ]]
image="Cascanto-$version.dmg"

work=.build/DMG
mkdir -p "$work"
python3 -m venv "$work/venv"
"$work/venv/bin/python" -m pip install --disable-pip-version-check --require-hashes \
    --only-binary=:all: -r Support/DMG/requirements.txt
xcrun swift Support/DMG/Background.swift "$work"
"$work/venv/bin/dmgbuild" -s Support/DMG/settings.py Cascanto "$work/$image"

# Check the read-only image an installer will actually receive.
hdiutil verify "$work/$image"
mount="$(mktemp -d "$PWD/$work/mount.XXXXXX")"
diskutil image attach --nobrowse --readOnly --mountPoint "$mount" "$work/$image"
trap 'diskutil eject "$mount" >/dev/null' EXIT
codesign --verify --deep --strict "$mount/Cascanto.app"
for arch in arm64 x86_64; do
    lipo -verify_arch "$arch" "$mount/Cascanto.app/Contents/MacOS/Cascanto"
done
"$work/venv/bin/python" -B Support/DMG/verify.py "$mount"
diskutil eject "$mount" >/dev/null
trap - EXIT
rmdir "$mount" 2>/dev/null || true

mv "$work/$image" "dist/$image"
(cd dist && shasum -a 256 "$image" > "$image.sha256")
echo "$PWD/dist/$image"
