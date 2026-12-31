# Developing PlayAtmos

Back to the [README](../README.md). How it works is in [internals.md](internals.md).

The code is Objective-C built with plain clang (no Xcode project). Most of it works
directly with FFmpeg's C API, which is simplest from C/Objective-C.

## Source files

- `src/Segmenter.[hm]`: demux, track choice, segment index, init/media segment writer, ALAC and
  H.264 fallbacks
- `src/AudioDecoder.[hm]`: sample-exact audio decoding and downmix, packet selection, WavPack seeking
  (shared by single files and albums)
- `src/Album.[hm]`: a folder of tracks as one timeline, and the reader for its tracks
- `src/SACD.[hm]`: an SACD disc image as one album: tracks, text, and its DSD as 88.2 kHz PCM
- `src/DSD.[hm]`: DSD to 88.2 kHz PCM (also for `SACD.m`), and the reader for `.dsf` files
- `src/DRPStream.[hm]`: continuous TrueHD Atmos decode by the Dolby Reference Player
- `src/FileInfo.[hm]`: tags, year, cover art and the File ▸ Info report
- `src/MP4Boxes.[hm]`: MP4 box writer, `hvcC` and `dec3` repairs
- `src/Packets.h`: small FFmpeg helpers these files share
- `src/Tracks.[hm]`: cue sheet reader, tracks (cue sheet or chapters) and their grouping into works
- `src/TrackList.[hm]`: the track list, in the player window, on an album's page and in the queue of the player bar
- `src/Library.[hm]`: the library's folders, the scan for albums and their index
- `src/LinkLine.[hm]`: a line of text with names that can be clicked, for the album page and its track list
- `src/Names.[hm]`: the names within artist and composer tags, for the library's filters
- `src/Films.[hm]`: title, year, format and picture of a film for the library
- `src/Posters.[hm]`: film posters from TMDB
- `src/LibraryWindow.[hm]`: the library's window (covers, search, sorting)
- `src/AlbumPage.[hm]`: the page of one album in the library
- `src/ProblemList.[hm]`: the list of what a scan could not add
- `src/VersionList.[hm]`: the versions of an album, listed from its page
- `src/PlayerBar.[hm]`: the bar along the bottom of the library
- `src/HLSServer.[hm]`: minimal keep-alive HTTP server on 127.0.0.1
- `src/Subtitles.[hm]`: subtitle reader/decoder and the overlay view
- `src/main.m`: AppKit app (AVPlayerView, menus, drag and drop, queue, output device and subtitle menus)

## Tools

- `tools/atmostest.m`: `info` prints the File ▸ Info report, `tracks` the cue sheet or chapter tracks, `check` is a one-line
  silent health check, `library` and `movies` scan folders into an index and list it, `dump` writes segments to disk, `play` plays through AVPlayer and captures
  per-channel RMS (`CAP_SERIES=1` for a 1 s time series). Pass your device UID as the
  6th argument.
- `tools/heighttest.py`: checks that every channel of 7.1.4, 5.1.4 and quad files goes to its own speaker (offline)
- `tools/sacdtest.py`: checks sound, tracks, text and library entries of made-up SACD images, also damaged ones (offline)
- `tools/dsftest.py`: the same for `.dsf` files, one by one and as gapless albums
- `tools/mixedtest.py`: checks albums whose tracks have different sample rates or channel layouts, bit by bit (offline)
- `tools/librarytest.py`: checks how the library finds albums and films and follows changes (offline)
- `tools/queuetest.py`: checks the queue, the track list, "last played", the library window, its player bar and queue, album pages, versions and the artist, composer, year and label filters in a scratch copy of the app
  (silent, one to two minutes); `--shots <folder>` draws the windows to PNGs instead, to look at after a change of layout
- `tools/formattest.py`: checks the format line shown in the player and the library for nine kinds of file (offline)
- `tools/subtest.m`: list subtitle tracks, print active cues at given times, optionally
  render the overlay to a PNG
- `tools/capture.m`: capture-only meter for testing the app itself
  (`open --env PLAYATMOS_VOLUME=0.03 -a build/PlayAtmos.app file.mkv`, then `build/capture 8`)
- `tools/audit.sh`: checks kept out of the normal build: `static` (clang analyzer and
  extra warnings), `sanitize` and `fuzz` (ASan/UBSan on test files and corrupted copies),
  `library <dir>` (sanitizer check over a media folder), `tsan` (Thread Sanitizer build of
  the app driven by `PLAYATMOS_STRESS`)
- `tools/segcompare.sh`: `save` records checksums of every segment served for the given files,
  `check` compares them after a code change (offline, silent; not for converted video, and
  TrueHD Atmos with DRP off)
- `tools/gaptest.py`: makes awkward files (audio that starts late, ends early or has holes, MPEG-TS,
  odd start times, damaged data …) and checks pictures, sound and sync of what is served for them;
  `--sound` compares the decoded audio of real files with FFmpeg's, `--truehd` tests a hole in
  TrueHD Atmos (offline, silent; needs NumPy)
- `tools/libcompare.py`: compares two builds over a media folder: tracks, segment sizes, playlists
- `tools/covercompare.sh`: compares the folder covers found with those of an earlier commit
- `tools/ioerrtest.sh`: makes reads of the given files fail, as on a network share in trouble, and
  checks that segments and the DRP decode recover (offline, silent)
- `tools/atmos2wav.sh`: TrueHD Atmos MKV → 7.1.4 WavPack + cue sheet (+ per-chapter WAVs) via DRP
- `tools/mbalbum.sh`: drafts atmos2wav's album metadata and cover from MusicBrainz
- `tools/wavcompare.py`: compares an album from atmos2wav with an older set of 7.1.4 WAVs (needs numpy)
- `tools/adm2wv.py`: ADM BWF albums that are a plain 7.1.4 mix → tagged 7.1.4 WavPack per track
- `tools/auditealbum.py`: drafts the same album metadata and cover from an audite.de album XML
- `tools/makeicon.m`: draws the app icon; `build.sh` turns it into `AppIcon.icns`
- `probe/`: the investigation programs behind the table in [internals.md](internals.md)

## Environment variables

Pass them to the app with `open --env NAME=value -a build/PlayAtmos.app <file>`.

| Variable | Effect |
|---|---|
| `PLAYATMOS_DRP=0` | don't use the Dolby Reference Player |
| `PLAYATMOS_DRP=<path to the .app>` | use a DRP installed elsewhere |
| `PLAYATMOS_DRP_DEBUG=1` | log each segment request as Atmos or bed |
| `PLAYATMOS_VOLUME=<0–1>` | playback volume, for quiet tests; settings are neither read nor saved unless `PLAYATMOS_PREFS` is set |
| `PLAYATMOS_PREFS=<suite>` | use separate settings |
| `PLAYATMOS_SEEK=<sec>` | start at this time |
| `PLAYATMOS_TRACK=<n>` | start at this track |
| `PLAYATMOS_QUIT=<sec>` | quit after this time |
| `PLAYATMOS_SNAPSHOT=<png>` | render the subtitle overlay 3 s after start, plus the whole window as `<name>-window.png` (AVKit's controls come out as blank shapes) |
| `PLAYATMOS_STRESS=<n>` | n random seeks/skips/subtitle switches and one reopen, then quit; settings as with `PLAYATMOS_VOLUME` |

## Testing through an output device

`build/atmostest play <file> <seekSec> <seconds> [volume] [deviceUID]` plays through AVPlayer and
captures a Loopback-style device's pass-through. The built-in default UID is specific to the
development machine, so pass your own (list UIDs with `system_profiler SPAudioDataType` or Audio MIDI
Setup).
