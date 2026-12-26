"""Verify the Finder layout and bundled resources before releasing a disk image."""

import hashlib
import plistlib
import subprocess
import sys
from pathlib import Path

from ds_store import DSStore

import settings


def require(condition, message):
    if not condition:
        raise SystemExit(message)


volume = Path(sys.argv[1])
app = volume / "Cascanto.app"
with (app / "Contents/Info.plist").open("rb") as file:
    info = plistlib.load(file)
expected_version = f"Cascanto {info['CFBundleShortVersionString']} ({info['CFBundleVersion']})"
version = subprocess.check_output([app / "Contents/MacOS/Cascanto", "--version"], text=True, timeout=15)
require(version.strip() == expected_version, f"Unexpected launch output: {version!r}")
# The audio engines and codecs are statically linked. A stale copy of
# either old codec framework would hide a packaging regression.
for name in ("ogg", "vorbis"):
    require(not (app / f"Contents/Frameworks/{name}.framework").exists(), f"Unexpected {name} framework")
sparkle = app / "Contents/Frameworks/Sparkle.framework/Versions/Current"
for binary in (
    app / "Contents/MacOS/Cascanto",
    sparkle / "Sparkle",
    sparkle / "Autoupdate",
    sparkle / "Updater.app/Contents/MacOS/Updater",
):
    architectures = subprocess.check_output(["lipo", "-archs", binary], text=True).split()
    require({"arm64", "x86_64"}.issubset(architectures), f"Expected universal {binary.name}, found {architectures}")
require((volume / "Applications").readlink() == Path("/Applications"), "Invalid Applications link")
require((volume / ".background.tiff").is_file(), "Missing Retina background")
with DSStore.open(str(volume / ".DS_Store"), "r") as store:
    require(store["."]["icvp"]["backgroundType"] == 2, "Expected an image background")
    for name, location in settings.icon_locations.items():
        require(store[name]["Iloc"] == location, f"Unexpected icon position for {name}")

resources = app / "Contents/Resources"
expected = {
    "Cascanto.icns",
    "LICENSE",
    "Resources/Bravura.otf",
    "Resources/Bravura-LICENSE.txt",
    "Resources/Sparkle-LICENSE.txt",
    "Resources/Polyphone-LICENSE.txt",
    "Resources/Sfizz-LICENSE.txt",
    "Resources/YouTubeKit-LICENSE.txt",
    "Resources/ZIPFoundation-LICENSE.txt",
    "Resources/Cascanto.metal",
    "Resources/Shorts.png",
    "Resources/SoundFonts/CREDITS.txt",
    "Resources/SoundFonts/JV1080_Nice_Piano_m.sf2",
    "YouTubeKit_YouTubeKit.bundle/Contents/Info.plist",
    "YouTubeKit_YouTubeKit.bundle/Contents/Resources/astring.umd.js",
    "YouTubeKit_YouTubeKit.bundle/Contents/Resources/meriyah.umd.js",
    "YouTubeKit_YouTubeKit.bundle/Contents/Resources/yt_ejs_helper.js",
    "ZIPFoundation_ZIPFoundation.bundle/Contents/Info.plist",
    "ZIPFoundation_ZIPFoundation.bundle/Contents/Resources/PrivacyInfo.xcprivacy",
}
actual = {str(path.relative_to(resources)) for path in resources.rglob("*") if path.is_file()}
require(actual == expected, f"Check missing or unexpected resources: {sorted(actual ^ expected)}")
bank = resources / "Resources/SoundFonts/JV1080_Nice_Piano_m.sf2"
digest = hashlib.sha256(bank.read_bytes()).hexdigest()
require(f"SHA-256 {digest}" in bank.with_name("CREDITS.txt").read_text(), "Unrecognized SoundFont")

for path in volume.rglob("*"):
    if path.is_file() and not path.is_symlink():
        data = path.read_bytes()
        require(b"/Users/" not in data and b"/home/" not in data, f"Local path in {path.name}")
