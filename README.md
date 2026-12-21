<p align="center">
  <img src=".github/Cascanto.png" width="128" height="128" alt="Cascanto app icon">
</p>

<h1 align="center">Cascanto for macOS</h1>

Cascanto plays MIDI, MusicXML, and MuseScore files on your Mac. Follow the score as notes fall onto the piano keys, or slow down a tricky passage to play along.

![Cascanto showing sheet music above colorful notes falling onto a piano keyboard](.github/Cascanto-Screenshot.png)

## Download

[Download the latest release](https://github.com/OrigamiDream/Cascanto/releases/latest) for Apple silicon and Intel Macs running macOS 15 or later with Metal support.

Open the `.dmg` file and drag **Cascanto** to **Applications**.

## Score presets and background video

Open the inspector’s **Score** tab. **Paper** keeps the ivory sheet. **Nocturne** shows white notation over the piano roll. Drag the handle to move the score’s lower edge without moving the keyboard or changing the speed of falling notes. Double-click the handle to reset it.

In Nocturne, **Divider blur** progressively softens falling notes as they pass behind the score. The notation stays sharp above the bottom margin, where a vertical Gaussian blur softens the playhead tip without widening it. **Roll behind score** adjusts how visible the falling notes are under the staff.

In Nocturne, drop a local movie onto the performance or choose one under **Background video**. To import from the web, click **Add Link**, paste a YouTube link or a direct HTTPS video file link, then click **Import**.

YouTube watch links, `youtu.be` share links, Shorts and embeds work for individual recorded videos. Cascanto uses [YouTubeKit](https://github.com/alexeichhorn/YouTubeKit) on your Mac to find a playable MP4. No separate downloader is required. Live streams and videos that require sign-in are unsupported. Only import videos you have permission to download and use.

The video starts at 50% opacity and follows the song silently during playback and MP4 export. Adjust **Video blur** to soften just the movie, or set it to 0% for a sharp picture. **Fill** crops to the window, **Fit** shows the whole frame, and **Loop video** repeats short clips. A positive **Offset** skips ahead in the video. A negative offset delays the video by that many seconds of song time.

When the song ends, the video keeps playing as it fades into the background color. Under **Export → Timing**, **Trailing margin** sets the fade duration for playback and MP4 export (2 seconds by default). Turn off **Fade background video** to skip the fade.

Cascanto embeds the full movie in the `.cascanto` file, including videos imported with **Add Link**. Once you save, you can move the project or delete the original movie. Playback and MP4 export work offline. The project grows by about the size of the movie. If you share the project, it includes any audio tracks and metadata in the imported file, even though the background plays silently.

For an older project that links to a movie, choose **Score → Nocturne → Background video → Embed** and save. If the movie has moved, use **Choose File** to locate it. Both options keep your video settings. Older versions of Cascanto can’t open projects with embedded video.

## Using SoundFonts

Open **Settings → SoundFonts → Add SoundFonts** and select files or a folder. You can also drop a folder onto the SoundFonts list. Each folder becomes a family in the Bank menu. Matching sets of named variations are grouped by style.

[Polyphone Synth Core](https://github.com/davy7125/polyphone/tree/02329f7278ded080b32304d97c3bec1855886fa1/sources/synth_core) plays SF2, SF3 and DLS banks, including the General MIDI bank supplied with macOS. It reads SF3 samples directly into memory. Cascanto keeps the original bank file and creates no decoded SF2 copy. In General MIDI mode each active MIDI port has its own synth and shares the loaded samples. Single-instrument playback reuses held keys from Polyphone so overlapping piano notes retain their independent durations.

### SFZ instruments

Keep sample folders and include files in place during import. Cascanto copies the recordings into Application Support and shares identical samples across presets.

Choose the preset in **Sound → Instruments → Bank**. Use **Single instrument** to play every part with it. In General MIDI mode, the SFZ supplies melodic program 0 and the system bank supplies other programs and drums.

Cascanto uses [sfizz](https://github.com/sfztools/sfizz) for SFZ playback and export. It comes with the app. The importer expands `#include` and `#define` directives so imported instruments remain playable when the source folder moves.

- sfizz handles loop points, sustain loops, release triggers, envelopes and velocity layers. See its [opcode support](https://sfztools.github.io/sfizz/) for details.
- Each preset uses its own map and referenced includes. Renaming a preset or adding another preset beside it leaves its velocity layers, tuning and panning unchanged. Gaps in a map remain silent.
- The bundled sfizz build follows the [SFZ cutoff default](https://sfzformat.com/opcodes/cutoff/). A frequency filter stays disabled until a cutoff is specified, including through inheritance. Explicit zero retains sfizz’s behavior.
- Instruments can define their own `<effect>` sections. For instruments with sends alone, Cascanto connects `effect1` to sfizz’s Fverb reverb and `effect2` to its MDA Detune chorus.
- Seeking reconstructs up to one second of audio history. Long sustains and effect tails can sound different from continuous playback.

## Building the audio libraries

Swift Package Manager and Xcode both link the included [CPolyphone](Vendor/CPolyphone.xcframework) and [CSfizz](Vendor/CSfizz.xcframework) libraries. Both support Apple silicon and Intel. To rebuild the libraries from their pinned sources, run `Support/Polyphone/build.sh` and `Support/Sfizz/build.sh` on macOS with Xcode, Git and CMake installed. Polyphone includes libsndfile for DLS and the Xiph Ogg and Vorbis libraries for SF3.

## License

Cascanto and its examples are licensed under the [GNU AGPL v3](LICENSE).

[JV1080 Nice Piano_m](Sources/Cascanto/Resources/SoundFonts/CREDITS.txt) by Xiaosu Du is included unchanged under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).

Third-party licenses · [Bravura](Sources/Cascanto/Resources/Bravura-LICENSE.txt) · [Sparkle](Sources/Cascanto/Resources/Sparkle-LICENSE.txt) · [YouTubeKit and dependencies](Sources/Cascanto/Resources/YouTubeKit-LICENSE.txt) · [ZIPFoundation](Sources/Cascanto/Resources/ZIPFoundation-LICENSE.txt) · [Polyphone and dependencies](Sources/Cascanto/Resources/Polyphone-LICENSE.txt) · [sfizz and dependencies](Sources/Cascanto/Resources/Sfizz-LICENSE.txt)
