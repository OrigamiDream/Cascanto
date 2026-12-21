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

Open the inspector’s **Score** tab. **Paper** keeps the ivory sheet. **Nocturne** shows white notation over the piano roll. Drag the handle to move the score’s lower edge without moving the keyboard or changing the speed of falling notes. Double-click the handle to reset it. In Nocturne, **Divider blur** progressively softens both the bottom of the score and the falling notes behind it. **Roll behind score** adjusts how visible the falling notes are under the staff.

Drop a local movie onto the performance or choose one under **Background video**. Use **Add Link** to import a direct HTTPS video file, such as a [Vimeo MP4 link](https://help.vimeo.com/hc/en-us/articles/12426150952593-How-to-access-my-video-s-direct-links). YouTube watch pages can’t be used because [YouTube prohibits overlays on its embedded player](https://developers.google.com/youtube/terms/required-minimum-functionality#overlays-and-frames).

The video starts at 50% opacity and follows the song silently during playback and MP4 export. **Fill** crops to the window, **Fit** shows the whole frame, and **Loop video** repeats short clips. A positive **Offset** skips ahead in the video. A negative offset delays the video by that many seconds of song time.

The project remembers the file location. Keep local movies in place. Link imports are saved in `~/Library/Application Support/Cascanto/Backgrounds` for offline use. **Show in Finder** locates the file. Removing a video from the project leaves the file on disk.

## License

Cascanto and its examples are licensed under the [GNU AGPL v3](LICENSE).

[JV1080 Nice Piano_m](Sources/Cascanto/Resources/SoundFonts/CREDITS.txt) by Xiaosu Du is included unchanged under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).

Third-party licenses · [Bravura](Sources/Cascanto/Resources/Bravura-LICENSE.txt) · [Sparkle](Sources/Cascanto/Resources/Sparkle-LICENSE.txt) · [ZIPFoundation](Sources/Cascanto/Resources/ZIPFoundation-LICENSE.txt) · [libogg and libvorbis](Sources/Cascanto/Resources/Xiph-LICENSE.txt)
