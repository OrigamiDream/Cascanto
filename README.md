# Cascanto

Cascanto is a native MIDI player for macOS. Follow the score on a grand staff, watch notes fall toward the keyboard, and see which keys are sounding. Slow down a passage, jump between measures, or loop a song while you practice.

## Install

Cascanto runs on Apple silicon and Intel Macs with macOS 15 or later and a Metal-capable GPU. When a release is available, download the DMG from the **Releases** section of this repository. Open it, drag **Cascanto** to **Applications**, then eject the disk image.

Builds are ad hoc signed and have not been notarized by Apple. macOS may ask for approval before the first launch. Ad hoc releases keep the hardened runtime enabled with a library validation exception because they lack a Team ID for loading Sparkle. Certificate-signed builds omit that exception.

## Play

Open a project from Finder, or launch Cascanto to browse **Recent Projects**. Choose cards or a list in the upper right. Cascanto remembers your choice and previews the selected song in each project.

Choose **New Cascanto** to start with an empty project. If you have no recent projects, Cascanto starts there automatically. The first empty project shows a short guide. Reopen it anytime from **Help → Getting Started**.

Press **⌘O** to open a project or a Standard MIDI file (format 0 or 1, PPQ timing). You can also choose *Daybreak* or *Afterglow* from **File → Examples**. Press **Space** to play or pause.

- Drop MIDI files into the window to build a playlist. **⌘S** saves the songs, order, appearance, and playback settings in a `.cascanto` project.
- Use **←** and **→** to move by measure. **⌘−** and **⌘=** adjust the speed. **⌘L** toggles repeat.
- Drag the divider to resize the score. Open the inspector with **⌘I** to adjust notation, note colors, and sound.
- Automatic playback uses piano or the macOS General MIDI synthesizer. **⌘D** selects an external SF2 or DLS bank. Projects store a reference to that bank, so keep it available when moving a project.

## Saving projects

By default, Cascanto creates `~/Documents/Cascanto` when you first save a new project and opens the Save dialog there. You can choose another location. Existing projects stay where you opened them.

If macOS asks for access to Documents, click **Allow** to use the default folder. If the folder is unavailable, choose **Save Elsewhere** or check **System Settings → Privacy & Security → Files & Folders → Cascanto** and click **Try Again**.

## Settings

Open **Cascanto → Settings…** with **⌘,**. Changes are saved as you make them.

- **General** sets the starting folder for Open and the first save of a project. You can also open *Daybreak* when there are no recent projects and show the inspector in new projects.
- **Projects** lets you try roll, score and sound settings on a separate, playable preview of *Daybreak*. New projects, MIDI imports into new windows, and examples inherit these defaults. Open and previously saved projects keep their own settings. **Reset All…** restores the original project defaults.
- **About** shows the app version and build. Sparkle checks for updates automatically by default. You can turn off background checks or choose **Check for Updates…** at any time.

## Build and test

Open `Cascanto.xcodeproj` in Xcode 26 or later and run the **Cascanto** scheme, or use Terminal on a Mac with Xcode selected.

```sh
swift test -c release
./build-app.sh
open dist/Cascanto.app
```

Run `./build-dmg.sh` with Python 3.11 or later to create a universal DMG and SHA-256 checksum in `dist/`. The script installs its pinned packaging tools in a local virtual environment under `.build/`.

The [release workflow](.github/workflows/release.yml) runs the tests and checks the mounted installer. A manual run only verifies the build. Pushing a tag such as `v1.2.0` sets the app version and publishes the DMG, checksum and signed `appcast.xml` to GitHub Releases. The app reads the feed from the latest release. The workflow run number supplies the increasing build number Sparkle compares.

For local signing, run `./build-appcast.sh` after `./build-dmg.sh` on the Mac with the `org.cascanto.app` Sparkle key in Keychain. Tagged builds use the matching `SPARKLE_PRIVATE_ED_KEY` GitHub Actions secret. Only the public key belongs in [Info.plist](Support/Info.plist). Keep a secure backup of the signing key and follow [Sparkle’s signing guidance](https://sparkle-project.org/documentation/) before changing keys.

## Licenses

Cascanto and its original examples are covered by the [GNU Affero General Public License v3](LICENSE). The bundled [Bravura music font](Sources/Cascanto/Resources/Bravura-LICENSE.txt) uses the SIL Open Font License 1.1. [JV1080 Nice Piano_m](Sources/Cascanto/Resources/SoundFonts/CREDITS.txt) by Xiaosu Du is included unchanged under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).

[Sparkle](https://sparkle-project.org/) is distributed with its [license and third-party notices](Sources/Cascanto/Resources/Sparkle-LICENSE.txt).
