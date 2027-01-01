# PlayAtmos

A small native macOS player that plays Dolby Atmos on your own speakers. It renders the Atmos
objects in MKV files to the speaker layout of a Core Audio output device, e.g. 7.1.4 speakers driven
directly by an audio interface, with no AV receiver, HDMI passthrough or offline conversion. It also
plays music albums from stereo to 7.1.4, and has a library for albums and films.

<img src="docs/images/library.jpg" width="900" alt="The library: covers of 7.1.4 albums, and along the bottom the bar with the playing track and its format, 7.1.4 WavPack at 48 kHz">

**Status:** early prototype, developed and tested on one Apple Silicon Mac running macOS 26 with a
12-channel 7.1.4 output device.

- [Getting started](#getting-started)
- [What it plays](#what-it-plays)
- [Using it](#using-it)
- [How it works](#how-it-works)
- [Limitations](#limitations)
- [More documentation](#more-documentation)

## Getting started

You need the Xcode Command Line Tools (`xcode-select --install`) and Homebrew's FFmpeg
(`brew install ffmpeg`). The app uses the installed FFmpeg libraries, so it is not self-contained.

```
./build.sh                 # -> build/PlayAtmos.app  (+ test tools in build/)
open build/PlayAtmos.app
```

**Set up your speakers first.** Apple renders to the speaker configuration of the output device:

1. In Audio MIDI Setup, select the device (or aggregate device), click *Configure Speakers…* and
   choose 7.1.4. On a multichannel device left unconfigured, Atmos comes out in stereo, and 7.1.4
   and 5.1.4 files don't play; PlayAtmos lists such devices last in its **Audio Output** menu.
2. Pick the device in PlayAtmos's **Audio Output** menu, or leave it on the system default.
3. Play a 7.1.4 channel-check clip and confirm each speaker by ear.

Virtual devices and multiple USB interfaces add latency, which affects lip sync unless the devices
report it.

## What it plays

| Audio | What you hear |
|---|---|
| Dolby Digital Plus Atmos (E-AC-3 JOC) | Atmos objects, rendered by Apple to your speaker layout |
| TrueHD Atmos | With Dolby's Reference Player installed: objects, rendered to 7.1.4. Without it: the bed, in up to 5.1 |
| 7.1.4 and 5.1.4 WAV or WavPack | Every channel on its own speaker, bit-exact |
| Other E-AC-3, AC-3, AAC | Passed to macOS unchanged |
| Other TrueHD, DTS, FLAC, PCM, Opus … | Decoded, up to 5.1. In 7.1 sources, the side and rear surrounds are mixed together |
| Quad (4.0) | On an output device with rear speakers (7.1, 7.1.4) the back channels play there, else from the surrounds |

If a file has several audio tracks, E-AC-3 Atmos is chosen first, then lossless tracks.

H.264, HEVC and AV1 video is played as it is (AV1 needs hardware support). Other video, such as VC-1,
MPEG-2 and XviD, is converted to H.264 during playback. MKV is the main container; MP4, MPEG-TS and
AVI files work too.

**TrueHD Atmos** needs the
[Dolby Reference Player](https://professional.dolby.com/product/media-processing-and-delivery/drp---dolby-reference-player),
which is optional and not included. It is an Intel program, so Apple Silicon Macs also need Rosetta.
Its license terms for this use are not established. The first file opened after installing it takes
about 15 s to start. After a jump ahead you hear the 7.1 bed, without heights, until the decoder
catches up: about 45 s for a 10-minute jump.

## Using it

Open files with ⌘O, drag them onto the window, or use "Open With" in Finder. For files on a network
share, mount it first (Finder → Go → Connect to Server) and open them from `/Volumes/…`.

| Key | Action |
|---|---|
| Space | play/pause |
| ← / → | skip 10 s back / forward |
| ⌘← / ⌘→ | previous / next track (⌘← first returns to the start of a track more than 3 s in) |
| ⌃⌘F | full screen |
| ⌘L | show or hide the track list |
| ⌘I | information about the file and how it is being played |
| ⇧⌘P | show the player |
| ⇧⌘L | show the library |
| ⌘F | search the library |
| ⇧⌘R | show the library's open or selected album, or the selected film, in the Finder |
| ⇧⌘O | add to the queue (or hold ⌥ while dropping files) |

The keyboard's media keys and Control Center work too.

**File ▸ Info** (⌘I) lists every stream, marks the ones playing, and shows whether macOS recognized
the Atmos. With `mediainfo` installed (`brew install media-info`), a button adds its full report.

### Albums and tracks

- **One file per album:** a cue sheet beside the audio file supplies its tracks; open either one.
  Without a cue sheet, the file's chapters are used. Cue sheets that span several audio files aren't
  supported.
- **One file per track:** open the folder. WavPack, FLAC, WAV or DSF tracks play as one album, in the order
  of their disc and track tags (or of the file names, if tags are missing or repeated). Tracks may differ in
  sample rate or channel layout, as some shops sell them, if the tags show that they are one album
  ([how](docs/tagging.md)). Subfolders aren't searched; choosing a folder that holds
  only folders in **Open** shows what is in it. If there are several file
  types, the one with the most files is played.
- **DSF files** (DSD): open one, or the folder of an album. The sound is converted to 88.2 kHz PCM while playing.
- **SACD disc image** (`.iso`): open the file or its folder. Its multichannel version plays, or the stereo one if that is
  all there is, with the tracks and titles from the disc, or from a cue sheet beside it
  ([how](docs/tagging.md#sacd-disc-images)). The sound is converted to 88.2 kHz PCM while
  playing.

Playback is gapless, except for a moment (under 0.1 s) where an album changes its channel layout, as from 5.1 to stereo. The window shows the cover, the current track and a track list;
double-click a track to play it. Composers are shown if the files are tagged with them. The **Tracks**
menu has the same list, and the chapters of films.

### Queue

Open or drop several files, folders or cue sheets to play them one after the other, in name order.
Adding to the queue doesn't interrupt what is playing. The track list shows the queue below the current
album, and what was played before in gray above it. An item that can't be opened is skipped.

There is a short gap between items. The queue can't be reordered and is forgotten on quitting.

### Library

Add folders with **Folders ▸ Add Folder…** or drop them on the library window; folders inside them
are searched too. The library looks for new and changed files once per launch, when it is first
shown, and whenever you choose **Folders ▸ Look for Changes** (for Music or Movies, whichever is
shown). It opens at launch until you close it. What is on a share that isn't mounted stays listed,
grayed out. Nothing is written to your folders: the index and small copies of the pictures are in
`~/Library/Application Support/PlayAtmos`. What could not be added is listed under **problems** at
the top of the window. To remove a folder, open its submenu in **Folders**.

- **Music** lists WavPack, FLAC, WAV and DSF albums and SACD disc images (one per folder), from stereo to 7.1.4; search for `7.1.4` to see only
  those. The first look through a large folder on a share takes a few minutes.
  - Click a cover to see its tracks, double-click it to play the album, or ⌥-double-click to queue it. A right click, also on the cover of an album's page, has **Show in Finder**.
  - Click an artist's or composer's name (also in the track list), the year or the label to see only those albums; Esc shows all again.
  - **Booklet** on an album's page opens its booklet, a PDF in the album's folder with "booklet" in its name, in Preview or your usual PDF app.
  - The discs of a set, in folders such as `disc1` and `disc2` side by side, appear as one album.
  - An album in several formats or editions appears once, as the version with the most channels, then
    the highest sample rate and bit depth. **Versions** on its page lists the others; there you can make
    another one primary, or remove one from the group (**…** or a right click). A removed one stays in
    that list, where **Return to Group** brings it back.

  <img src="docs/images/album.png" width="700" alt="An album's page: cover, artist, format, a button for its 3 versions, and the tracks with the playing one marked">

- **Movies** lists films with their year and length, and how far each was watched. Double-click one to
  play it.

Search finds albums, artists, composers, years, track titles and films, by the beginnings of words.
The menu beside the search field sorts; "By Date" means when the files were last changed.

The bar along the bottom shows what is playing and in which format, such as
`7.1.4 · WavPack · 96 kHz · 24-bit` (`7.1 → 5.1` means mixed down to 5.1), and has the playback controls. The button at its right end lists the queue. Click elsewhere on the bar to go
to the playing album's page, and again to go back to where you were. For films, and for music that isn't in
the library, a click shows or hides the player window instead (**View ▸ Show Player**, ⇧⌘P, always shows
it). Music goes on when that window is closed; films pause.

**Film posters** come from an image beside the film or embedded in it, otherwise a still is used.
Posters can also come from [The Movie Database](https://www.themoviedb.org) (TMDB). This is off, and
nothing is looked up online, until you save the "API Read Access Token" of your own TMDB account as
`~/Library/Application Support/PlayAtmos/tmdb-token`. Then the title and year of each film without a
poster of its own are sent to TMDB. This product uses the TMDB API but is not endorsed or certified by
TMDB.

### Subtitles

The **Subtitles** menu lists the file's own tracks and sidecar files in the same folder or in a
`Subs`/`Subtitles` subfolder.

- Text: SubRip, ASS/SSA, WebVTT and mov_text, shown as plain text. Sidecar files (`.srt`, `.ass`,
  `.ssa`, `.vtt`) must be UTF-8.
- Images: PGS (Blu-ray), VobSub (DVD, also as `.idx`/`.sub` files) and DVB.

Subtitles in your preferred language (from System Settings) are turned on automatically if the audio
is in a language you don't use. Otherwise only a *forced* track (foreign-dialogue lines) is.

### Picking up where you left off

- Films (videos of 10 minutes or more) resume where you left them, unless that was in the first minute
  or the last 5%. **Playback ▸ Start from Beginning** goes back to the start.
- Opened without a file, the app shows what was played last, paused.
- **File ▸ Open Recent** lists the last 15 files; **Clear Menu** there also forgets what was played last.
- The chosen output device is remembered. While it isn't connected, the system default is used.

## How it works

On macOS, only AVPlayer renders Atmos objects. These are the results of testing each path on macOS
26.7 with E-AC-3 JOC:

| Path | Result |
|---|---|
| AudioToolbox `AudioConverter` | 5.1 bed only |
| `AVAssetReader` → 7.1.4 PCM | 5.1 bed only (heights silent) |
| `AVSampleBufferAudioRenderer` | 5.1 bed only |
| **`AVPlayer`** (MP4 or HLS) | **Objects rendered** |

But AVPlayer can't open MKV. So PlayAtmos repackages the file while it plays, segment by segment, and
serves it to AVPlayer as an HLS stream from a small web server on `127.0.0.1`:

```
MKV ─libavformat demux─▶ Segmenter ─fMP4 segments (stream copy)─▶ HLSServer (localhost HTTP)
                                                                     │
                     7.1.4 device ◀─ Apple Atmos renderer ◀─ AVPlayer ┘
```

E-AC-3 Atmos passes through untouched. Details, other formats and test results are in
[docs/internals.md](docs/internals.md).

## Limitations

- Without the Dolby Reference Player, TrueHD Atmos plays without its objects. With it, rendering is
  always to 7.1.4, whatever the output device.
- 7.1.4 and 5.1.4 files, and TrueHD Atmos with the Dolby Reference Player, need a 7.1.4 output device.
  Most others refuse them; they are not mixed down.
- DTS:X objects are not rendered; the DTS bed plays.
- 7.1 without heights plays as 5.1 when PlayAtmos has to decode it (see the table above).
- Height layouts other than 7.1.4 and 5.1.4 (e.g. 7.1.2) lose their heights. A file with wrong channel
  labels plays wrongly.
- The output device keeps its sample rate; macOS converts files with another one.
- The audio track can't be chosen.
- Subtitle styling (ASS) is not shown.
- Dolby Vision profile 5 is not handled specially.
- If the video starts after the audio, the sound before the first picture is skipped.

## More documentation

- [Tagging music](docs/tagging.md): what a well-tagged album looks like, for each format
- [Converting to 7.1.4 files](docs/converting.md): command-line tools that turn TrueHD Atmos discs and
  ADM BWF downloads into tagged 7.1.4 albums
- [How PlayAtmos works](docs/internals.md): design, findings and what has been verified
- [Developing PlayAtmos](docs/development.md): source files, test tools and environment variables

## License

GPL-3.0 (see `LICENSE`). The app links against FFmpeg's libraries; Homebrew's FFmpeg build includes GPL
components.
