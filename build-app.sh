#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
case "${1:-release}" in
    debug) config=Debug; archs="$(uname -m)" ;;
    release) config=Release; archs="arm64 x86_64" ;;
    *) echo "Usage: ./build-app.sh [debug|release]" >&2; exit 2 ;;
esac

settings=("ARCHS=$archs")
if [[ -n "${CASCANTO_VERSION:-}" ]]; then
    [[ "$CASCANTO_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Expected version X.Y.Z" >&2; exit 2; }
    settings+=("MARKETING_VERSION=$CASCANTO_VERSION")
fi
if [[ -n "${GITHUB_RUN_NUMBER:-}" ]]; then
    settings+=("CURRENT_PROJECT_VERSION=$GITHUB_RUN_NUMBER")
fi

xcodebuild -quiet -project Cascanto.xcodeproj -scheme Cascanto \
    -configuration "$config" -destination 'generic/platform=macOS' \
    -derivedDataPath .build/Xcode ONLY_ACTIVE_ARCH=NO \
    "${settings[@]}" build
product=".build/Xcode/Build/Products/$config/Cascanto.app"
codesign --verify --deep --strict "$product"

# Copy the signed bundle as a unit so an upgrade can't retain old resources.
mkdir -p dist
stage="$(mktemp -d dist/.stage.XXXXXX)"
cleanup() {
    if [[ -d "$stage/previous.app" && ! -e dist/Cascanto.app ]]; then
        mv "$stage/previous.app" dist/Cascanto.app
    fi
    rm -rf "$stage"
}
trap cleanup EXIT
ditto --noextattr "$product" "$stage/Cascanto.app"
codesign --verify --deep --strict "$stage/Cascanto.app"
# Static signature checks can pass even when dyld rejects embedded frameworks.
"$stage/Cascanto.app/Contents/MacOS/Cascanto" --version >/dev/null
if [[ -d dist/Cascanto.app ]]; then
    mv dist/Cascanto.app "$stage/previous.app"
fi
mv "$stage/Cascanto.app" dist/Cascanto.app
echo "$PWD/dist/Cascanto.app"
