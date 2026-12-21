<p align="center">
  <img src=".github/Cascanto.png" width="128" height="128" alt="Cascanto app icon">
</p>

<h1 align="center">Cascanto for macOS</h1>

Cascanto plays MIDI, MusicXML, and MuseScore files on your Mac. Follow the score as notes fall onto the piano keys, or slow down a tricky passage to play along.

![Cascanto showing sheet music above colorful notes falling onto a piano keyboard](.github/Cascanto-Screenshot.png)

## Download

[Download the latest release](https://github.com/OrigamiDream/Cascanto/releases/latest) for Apple silicon and Intel Macs running macOS 15 or later with Metal support.

Open the `.dmg` file and drag **Cascanto** to **Applications**.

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

Third-party licenses · [Bravura](Sources/Cascanto/Resources/Bravura-LICENSE.txt) · [Sparkle](Sources/Cascanto/Resources/Sparkle-LICENSE.txt) · [ZIPFoundation](Sources/Cascanto/Resources/ZIPFoundation-LICENSE.txt) · [Polyphone and dependencies](Sources/Cascanto/Resources/Polyphone-LICENSE.txt) · [sfizz and dependencies](Sources/Cascanto/Resources/Sfizz-LICENSE.txt)
