#!/bin/bash
# Regenerate the checked-in universal library. Normal app builds need no CMake.
set -euo pipefail
cd "$(dirname "$0")/../.."
revision=8f58bd979305f454989c9c783c6ec0a21fe8dc41
work="${SFIZZ_WORK:-$PWD/.build/sfizz/$revision}"
source="$work/sfizz-current"
cache="$work/cache"
build="$work/universal"
mkdir -p "$work"
if [[ ! -e "$source/.git" ]]; then
    git init -q "$source"
    git -C "$source" fetch -q --depth 1 https://github.com/sfztools/sfizz.git "$revision"
    git -C "$source" checkout -q --detach "$revision"
fi
test "$(git -C "$source" rev-parse HEAD)" = "$revision"
git -C "$source" diff --exit-code HEAD
# Distinguish an absent filter cutoff from an explicit zero after sfizz
# resolves inherited opcodes. See https://sfzformat.com/opcodes/cutoff/
filterPatch="$PWD/Support/Sfizz/default-filter.patch"
git -C "$source" apply "$filterPatch"
trap 'git -C "$source" apply --reverse "$filterPatch"' EXIT
# Keep local checkout paths out of diagnostic strings in the distributed library.
map="-ffile-prefix-map=$work=sfizz"
cmake -S "$source" -B "$build" -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    "-DCMAKE_C_FLAGS=\"$map\"" "-DCMAKE_CXX_FLAGS=\"$map\"" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
    '-DCMAKE_OSX_ARCHITECTURES=arm64;x86_64' -DSFIZZ_RENDER=OFF \
    -DSFIZZ_UNRANDOMIZE=OFF -DSFIZZ_JACK=OFF -DSFIZZ_SHARED=OFF \
    -DSFIZZ_BUNDLED_STATIC=ON -DENABLE_LTO=OFF -DCPM_SOURCE_CACHE="$cache"
cmake --build "$build" --target sfizz_static --parallel "${JOBS:-8}"

# Mirror the sfizz parser target's public include paths and build options.
stage="$(mktemp -d "$work/stage.XXXXXX")"
mkdir "$stage/Headers"
cp "$source/src/"{sfizz.h,sfizz_message.h} Support/Sfizz/{CascantoSFZ.h,module.modulemap} "$stage/Headers"
xcrun clang++ -std=c++17 -arch arm64 -arch x86_64 -mmacosx-version-min=15.0 \
    -O3 -DNDEBUG "$map" "-ffile-prefix-map=$PWD=." -DSFIZZ_MIDI_CC_COUNT=512 -I "$source/src" -I "$source/src/sfizz" \
    -isystem "$cache"/absl/*/ -isystem "$cache"/simde/*/ \
    -c Support/Sfizz/CascantoSFZ.cpp -o "$stage/Import.o"
xcrun libtool -static -no_warning_for_no_symbols -o "$stage/libCSfizz.a" "$build/src/libsfizz.a" "$stage/Import.o"
for arch in arm64 x86_64; do
    xcrun lipo -archs "$stage/libCSfizz.a" | grep -qw "$arch"
done
xcodebuild -create-xcframework -library "$stage/libCSfizz.a" -headers "$stage/Headers" \
    -output "$stage/CSfizz.xcframework"
mkdir -p Vendor
if [[ -e Vendor/CSfizz.xcframework ]]; then mv Vendor/CSfizz.xcframework "$stage/previous.xcframework"; fi
mv "$stage/CSfizz.xcframework" Vendor/
{
    echo "sfizz $revision — https://github.com/sfztools/sfizz"
    echo "Cascanto modification: disable unconfigured filters (Support/Sfizz/default-filter.patch)."
    for file in "$source"/{LICENSE,AUTHORS.md} "$source"/external/{atomic_queue/LICENSE,cephes/LICENSE.txt,cpuid/LICENSE.rst,cpuid/platform/LICENSE.rst,hiir/license.txt,jsl/LICENSE.md,kiss_fft/COPYING,mda/LICENSE,spline/LICENSE,st_audiofile/LICENSE.md,st_audiofile/thirdparty/stb_vorbis/LICENSE,tunings/LICENSE.md} \
        "$cache"/{absl,dr_libs,libaiff}/*/LICENSE "$cache"/pugixml/*/LICENSE.md "$cache"/{simde,wavpack}/*/COPYING; do
        printf '\n--- %s ---\n\n' "${file#"$work"/}"
        cat "$file"
    done
} | LC_ALL=C sed -E 's/[[:space:]]+$//' > Sources/Cascanto/Resources/Sfizz-LICENSE.txt
