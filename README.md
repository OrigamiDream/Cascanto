# Cascanto

Cascanto is a native MIDI, MusicXML and MuseScore player for macOS. Follow the score, watch notes fall toward the keyboard, and see which keys are sounding. Slow down a passage, jump between measures, or loop a song while you practice.

## Install

Cascanto runs on Apple silicon and Intel Macs with macOS 15 or later and a Metal-capable GPU. When a release is available, download the DMG from the **Releases** section of this repository. Open it, drag **Cascanto** to **Applications**, then eject the disk image.

Builds are ad hoc signed and have not been notarized by Apple. macOS may ask for approval before the first launch. Ad hoc releases keep the hardened runtime enabled with a library validation exception because they lack a Team ID for loading Sparkle. Certificate-signed builds omit that exception.

## Play

Open a project from Finder, or launch Cascanto to browse **Recent Projects**. Choose cards or a list in the upper right. Cascanto remembers your choice and previews the selected song in each project.

Right-click a card or row to open the project, rename its file, or show it in Finder. **Remove from List** clears the entry from Recent Projects and **File → Open Recent**. The file stays on disk.

Choose **New Cascanto** to start with an empty project. If you have no recent projects, Cascanto starts there automatically. The first empty project shows a short guide. Reopen it anytime from **Help → Getting Started**.

Press **⌘O** to open a project or a song. Cascanto reads Standard MIDI (`.mid` and `.midi`, format 0 or 1 with PPQ timing), MusicXML (`.musicxml`, `.xml` and compressed `.mxl`) and MuseScore (`.mscz` and `.mscx`) directly. You can also choose *Daybreak* or *Afterglow* from **File → Examples**. Press **Space** to play or pause.

- Drop files into the window or press **⌘P** to mix songs of any supported format in a playlist. **⌘S** embeds the original files in a `.cascanto` project with the playlist order, appearance and playback settings. The imported files stay untouched.
- Use **←** and **→** to move by measure. **⌘−** and **⌘=** adjust the speed. **⌘L** toggles repeat.
- Drag the divider to resize the score. Open the inspector with **⌘I** to adjust notation, note colors, and sound.
- In the **Sound** inspector, choose a **Bank** for playback and MP4 export. **⌘D** imports a bank and selects it for the current project without changing the playback mode.

### Play multiple instruments with a SoundFont

Choose **General MIDI** and select a bank such as **MS Basic.sf3**. Cascanto follows the song’s instrument changes on each MIDI channel and plays drum kits on channel 10. If the bank lacks a requested instrument, the system bank plays that part. **Automatic** follows the same rules for songs with instrument changes or percussion and keeps the piano player for piano-only music.

To assign sounds yourself, expand **Channel instruments** with an imported bank selected. Choose an instrument for each channel, or leave it on **Follow song** to honor the file’s program changes. Assignments apply across the project, including tracks that share the same channel. Changing banks clears the assignments.

**Single instrument** plays one program for all parts. If an older project opens in this mode, switch to **General MIDI** to hear its orchestration.

## Export a song

Select a song and open **Export** in the right inspector. Choose **MP4** or **MIDI**. You can also open either format from the **File** menu.

### MIDI

Press **⇧⌘E**, then click **Export MIDI…** to save a Standard MIDI file (`.mid`). Imported MIDI files are copied exactly. For MusicXML and MuseScore, Cascanto writes the performed notes, including ornaments, with a conductor track for tempo and signatures and one track per staff. Instrument and pedal changes are included.

MIDI keeps the song’s original tempo and dynamics. Practice speed, playback volume and sound banks do not affect the file.

### MP4

Press **⌘E** to open the movie options. Choose a resolution, frame rate and video quality. **Custom** accepts even pixel dimensions, including portrait layouts. Leave **Include audio** on to use the current instruments and volume. Click **Export MP4…** to choose a destination.

Under **Timing**, adjust **Leading margin** and **Trailing margin** independently from 0 to 5 seconds in half-second steps. By default, notes approach the keyboard for 1 second before playback and the movie continues for 2 seconds after the song. The last notes can ring out while strike effects fade. If the effects need longer, Cascanto extends the ending automatically. **Movie duration** includes both margins and any extension.

The movie shows the score, piano roll and keyboard with the current colors, effects and divider position. It plays the selected song once from the beginning at the chosen speed. Repeat and playlist transitions are ignored. The default is 1080p at 60 fps with H.264 video and stereo AAC audio.

You can keep working while the movie renders. Return to **Export** to check progress, cancel or show the finished file in Finder. Closing the project cancels an unfinished export. An existing movie is replaced only after the new file is complete.

## Following a written score

MusicXML and MuseScore files supply the staves, voices, clefs, key signatures, rests and written rhythms. Cascanto displays ties, slurs, dynamics, grace notes, lyrics and common articulations. Trills, turns, mordents, arpeggios and single or alternating tremolos play as a sequence of notes while the score keeps the written symbols. MIDI files use the grand staff transcription and its quantize and split pitch controls.

Enable **Tempo, markers and pedal** in the score inspector to follow sustain pedal changes. Grey brackets show pedals that the MuseScore file hides in print. Hiding the annotations in Cascanto leaves sustain playback unchanged.

Choose **2–8 measures** in the score inspector. Cascanto keeps beats evenly spaced for the playhead and carries the last measure into the next system. It lays out the music again, so page breaks, beams, ties and spacing can differ from the printed score. Playback follows the written measure order without expanding repeats or jumps. Unsupported markings may be omitted. Cascanto uses its own audio engine and the selected sound bank. No MuseScore installation is required.

## Saving projects

By default, Cascanto creates `~/Documents/Cascanto` when you first save a new project and opens the Save dialog there. You can choose another location. Existing projects stay where you opened them.

If macOS asks for access to Documents, click **Allow** to use the default folder. If the folder is unavailable, choose **Save Elsewhere** or check **System Settings → Privacy & Security → Files & Folders → Cascanto** and click **Try Again**.

## Settings

Open **Cascanto → Settings…** with **⌘,**. Changes are saved as you make them.

- **General** sets the starting folder for Open and the first save of a project. You can also open *Daybreak* when there are no recent projects and show the inspector in new projects.
- **Projects** lets you try roll, score and sound settings on a separate, playable preview of *Daybreak*. New projects, songs imported into new windows, and examples inherit these defaults. Open and previously saved projects keep their own settings. **Reset All…** restores the original project defaults.
- **SoundFonts** lets you add one or more SF2, SF3 or DLS files with **Add SoundFonts…** or by dropping them into the list. They appear in the **Bank** menu for every project and in **Projects** settings.
- **About** shows the app version and build. Sparkle checks for updates automatically by default. You can turn off background checks or choose **Check for Updates…** at any time.

Cascanto copies imported banks to `~/Library/Application Support/Cascanto/SoundFonts/`. You can delete the originals after import. Removing a bank from the list keeps its copy for projects that use it. **Show in Finder** opens the folder. Projects reference these copies, so import the bank again if you move a project to another Mac. For older projects that refer to an external file, use **⌘D** to import it and save the project before deleting the original.

For SF3 banks such as MuseScore’s **MS Basic.sf3**, Cascanto keeps the original SF3 and decodes Ogg Vorbis samples during import. Playback and MP4 export share the decoded copy in `~/Library/Caches/Cascanto/SoundFonts/`. It can be much larger than the original (about 467 MiB for MS Basic). If you clear the cache, Cascanto rebuilds it the next time you use the bank.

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
[ZIPFoundation](https://github.com/weichsel/ZIPFoundation) reads compressed scores under the [MIT license](Sources/Cascanto/Resources/ZIPFoundation-LICENSE.txt).
[libogg](https://github.com/sbooth/ogg-binary-xcframework) and [libvorbis](https://github.com/sbooth/vorbis-binary-xcframework) decode SF3 samples under the [Xiph.org BSD license](Sources/Cascanto/Resources/Xiph-LICENSE.txt).
