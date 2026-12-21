#!/bin/bash
# Rebuild the universal macOS library. Everything stays in the local build directory.
set -euo pipefail
cd "$(dirname "$0")/../.."
work="${POLYPHONE_WORK:-$PWD/.build/polyphone}"
mkdir -p "$work"
work="$(cd "$work" && pwd)"
jobs="${JOBS:-8}"
checkout() {
    local path="$work/$1" repo="$2" revision="$3"
    if [[ ! -e "$path/.git" ]]; then
        git init -q "$path"
        git -C "$path" remote add origin "https://github.com/$repo.git"
        git -C "$path" fetch -q --depth 1 --filter=blob:none origin "$revision"
        if [[ "$1" = polyphone ]]; then git -C "$path" sparse-checkout set sources/synth_core; fi
        git -C "$path" checkout -q --detach "$revision"
    fi
    test "$(git -C "$path" rev-parse HEAD)" = "$revision"
    git -C "$path" diff --exit-code HEAD
}
checkout polyphone davy7125/polyphone 02329f7278ded080b32304d97c3bec1855886fa1
checkout sndfile libsndfile/libsndfile 72f6af15e8f85157bd622ed45b979025828b7001
checkout ogg xiph/ogg be05b13e98b048f0b5a0f5fa8ce514d56db5f822
checkout vorbis xiph/vorbis 0657aee69dec8508a0011f47f3b69d7538e9d262

prefix="$work/prefix"
flags="-ffile-prefix-map=$work=polyphone"
common=(-DCMAKE_BUILD_TYPE=Release -DCMAKE_POLICY_VERSION_MINIMUM=3.5
    -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 '-DCMAKE_OSX_ARCHITECTURES=arm64;x86_64'
    "-DCMAKE_C_FLAGS=\"$flags\"" "-DCMAKE_CXX_FLAGS=\"$flags\""
    -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF "-DCMAKE_INSTALL_PREFIX=$prefix")
for dep in ogg vorbis sndfile; do
    cmake -S "$work/$dep" -B "$work/build-$dep" "${common[@]}" "-DCMAKE_PREFIX_PATH=$prefix" \
        -DBUILD_PROGRAMS=OFF -DBUILD_EXAMPLES=OFF -DENABLE_EXTERNAL_LIBS=OFF -DENABLE_MPEG=OFF
    cmake --build "$work/build-$dep" --parallel "$jobs"
    cmake --install "$work/build-$dep"
done
cmake -S Support/Polyphone -B "$work/core" "${common[@]}" "-DSOURCE_DIR=$work/polyphone/sources/synth_core" \
    "-DDEPS=$prefix"
cmake --build "$work/core" --parallel "$jobs"
stage="$(mktemp -d "$work/stage.XXXXXX")"
mkdir -p "$stage/Headers/CPolyphone"
cp Support/Polyphone/{CPolyphone.h,module.modulemap} "$stage/Headers/CPolyphone"
xcrun libtool -static -no_warning_for_no_symbols -o "$stage/libCPolyphone.a" \
    "$work/core/"{libbridge.a,engine/libpolyphone_synth_core.a} "$prefix/lib/"{libsndfile,libvorbisfile,libvorbis,libogg}.a
for arch in arm64 x86_64; do
    xcrun lipo -archs "$stage/libCPolyphone.a" | grep -qw "$arch"
done
xcodebuild -create-xcframework -library "$stage/libCPolyphone.a" -headers "$stage/Headers" \
    -output "$stage/CPolyphone.xcframework"
mkdir -p Vendor
if [[ -e Vendor/CPolyphone.xcframework ]]; then mv Vendor/CPolyphone.xcframework "$stage/previous.xcframework"; fi
mv "$stage/CPolyphone.xcframework" Vendor/
{
    echo "Polyphone Synth Core — © 2013–2026 Davy Triponney, GPL v3 or later"
    echo "libsndfile — © Erik de Castro Lopo and contributors, LGPL 2.1 or later"
    for dep in polyphone sndfile vorbis ogg; do echo "$dep $(git -C "$work/$dep" rev-parse HEAD)"; done
    for file in polyphone/LICENSE.txt sndfile/COPYING sndfile/src/{ALAC/LICENSE,GSM610/COPYRIGHT} vorbis/COPYING ogg/COPYING; do
        printf '\n--- %s ---\n\n' "$file"
        sed 's/[[:space:]]*$//' "$work/$file"
    done
} > Sources/Cascanto/Resources/Polyphone-LICENSE.txt
