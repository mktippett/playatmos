# PlayAtmos

A small native macOS player for MKV files with Dolby Atmos. It renders E-AC-3 JOC
(Dolby Digital Plus Atmos) objects to whatever speaker layout the Core Audio output
device has, e.g. 7.1.4 speakers driven directly by an audio interface (no AVR or HDMI
passthrough). No offline conversion: the MKV is remuxed on the fly,
segment by segment, as playback needs it. It also plays 7.1.4 WAV and WavPack files, albums
with cue sheets and folders of lossless tracks, and TrueHD Atmos if Dolby's Reference Player
is installed. A library shows your albums with height channels and your films.

**Status:** early prototype. Developed and tested on one Apple Silicon Mac running
macOS 26 with a 12-channel 7.1.4 output device.

```
./build.sh                 # -> build/PlayAtmos.app  (+ test tools in build/)
open build/PlayAtmos.app   # ⌘O, drag a file onto the window, or "Open With" in Finder
```

Files on network shares play fine once the share is mounted (Finder → Go → Connect to
Server, e.g. `nfs://server/export`); open them from `/Volumes/…`. `nfs://` URLs can't be
opened directly.

Requirements: Command Line Tools (clang) and Homebrew `ffmpeg` (the app links
`/opt/homebrew/lib/libav*.dylib`, so it is not self-contained).

Controls: AVKit's standard controls (scrubber, play/pause, full-screen button),
plus Space = play/pause, ← / → = skip 10 s, ⌃⌘F = full screen. The **Audio Output** menu
picks a device, remembered between launches. The default is to follow the system output, also
while the chosen device isn't connected. The **Subtitles** menu lists
the file's subtitle tracks and any sidecar files. **File ▸ Info** (⌘I) opens a panel
listing the container, every stream (codec, language, channels, bitrate, HDR, flags,
title) with ▶ marking the ones playing, what is done to the audio and video, and whether
AVPlayer recognized the Atmos, plus HDR/Dolby Vision metadata and chapters. If the
`mediainfo` command-line tool is installed (`brew install media-info`), a button adds
its full report below.

Audio-only files (e.g. Atmos music in MKV) get a compact window with AVKit's inline
control bar and a card showing the cover art (an attached picture or image attachment; failing
that, the likeliest image in the file's folder, in a subfolder such as `Scans` or `Artwork`, or in
the folder above; back covers, discs and booklets are passed over),
title, artist and album from the tags, and the audio format. Files with tracks (below) show
the current track's title and number. Untagged files take
"Artist - Title" from the filename, dropping release details such as `(DDP BD 1536 5.1.4)`.
The app also registers with macOS Now Playing, so the keyboard's play/pause key and
Control Center work while it is in the background.

**View ▸ Library** (⇧⌘L, or the grid button on the player's card) shows what is in folders you choose, in two
sections, Music and Movies. Add folders with **Folders ▸ Add Folder…** or by dropping them on the window; folders
inside them are searched too. New and changed files are looked for whenever the library is opened. While a share
isn't mounted, what is on it stays listed, grayed out. Nothing is written to your folders: the index and small copies
of the pictures are in `~/Library/Application Support/PlayAtmos`. The library opens at launch until you close it.

The bar along the bottom of the library shows what is playing, with the current track's time, the controls and the
volume; a click elsewhere on it shows or hides the player window. Music started from the library plays without that
window and goes on when it is closed. A film opens it, and pauses when it is closed.

Music lists albums with height channels (7.1.4 or 5.1.4, WavPack or WAV); other formats aren't listed yet. An album is
a file, with its cue sheet if there is one, or a folder of tracks. The discs of a set, in folders such as `disc1` and
`disc2` side by side, are shown as one album and play one after the other. The search field (⌘F) looks in albums, artists,
years and track titles, for words that begin with what you type. An album found by a track shows its title under the
cover, and its page opens with that track selected; ↓ or Return goes on to the covers, Esc empties the field. The menu beside it sorts, ascending or descending (By Date: when the files were last changed).
A click on a cover opens the album's page, with its tracks: double-click one (or Return) to
start there, Esc goes back. Double-click or Return on a cover plays the album, with ⌥ it is queued; the buttons over a
cover do the same.

Movies lists films, one per video file, with year, length and "4K" or "Atmos" where that applies; all of it can be
searched. A double-click plays one. Title and year come from the file's name, or from the folder's if the file's has no
year. The picture is a poster beside the film (named after it, or `poster`, `cover`, `folder`, `front`) or the embedded
cover, otherwise a still from the film. A bar shows how far a film was watched, and it resumes there. Samples, trailers
and extras are left out, going by their names and sizes.

Posters can also come from [The Movie Database](https://www.themoviedb.org) (TMDB). That is off, and nothing is
looked up online, until you save the "API Read Access Token" of your own TMDB account as
`~/Library/Application Support/PlayAtmos/tmdb-token`. Then the title and year of each film without a poster of its
own are sent to TMDB. This product uses the TMDB API but is not endorsed or certified by TMDB.

**File ▸ Open Recent** lists the last 15 files. Films (video files of 10 minutes or more)
resume where they were left, unless that was in the first minute or the last 5%;
**Playback ▸ Start from Beginning** goes back to the start. Started without a file, the app shows
what was played last, music included, paused where it was left (or an empty window if that can't
be opened); **Clear Menu** in Open Recent forgets it too. Finder offers PlayAtmos under
"Open With" for MKV, WAV, WavPack and cue files without making it their default app.

Tracks: a cue sheet (`.cue`) opens the audio file it describes, and an audio file opens with
the cue sheet of the same name beside it, so an album in one `.wv` has named tracks. Otherwise
the file's chapters are used. The **Tracks** menu lists them, ⌘→ / ⌘← go to the next or
previous track (⌘← first returns to the start of a track more than 3 s in), and Now Playing
shows the current track of audio-only files. Changing track is a seek in the same file, so
playback across tracks is gapless. Cue sheets that span several audio files aren't supported.

Folders: open or drop a folder of WavPack, FLAC or WAV tracks to play it as one gapless album,
in the order of the disc and track tags (file names if any tag is missing or repeated), with the
tracks in the same menu. All tracks must have the same sample rate and channel layout.
Subfolders aren't searched. If the folder holds several file types, the one with the most files
is played; a folder with a single such file plays that file.

Queue: open or drop several files, folders or cue sheets to play them one after the other, in
name order (images, PDFs, text and subtitle files among them are ignored). **File ▸ Add to
Queue…** (⇧⌘O), or holding ⌥ while dropping, adds to the queue without interrupting what is
playing. ⌘→ on the last track goes to the next item, ⌘← at the start of the first track to the
one before. An item that can't be opened is skipped, with the reason shown.

Track list: with music, the window shows the album's tracks with their lengths, below them the
queue and above them, in gray, what was played before. Double-click (or Return) plays a row. The
button above the player controls, which shows how many tracks and items are left, or ⌘L hides the list. The
**Tracks** menu has the same rows, for films too (chapters and queue). Neighboring tracks whose
titles share the text before a colon ("Quartet No. 9: I. Allegro") are grouped under that work.

Year: from the cue sheet (`REM DATE`), the original release date or the date in the tags, or a
year in brackets in the folder's name ("Artist - Album (1984)"), in that order. Folder albums
whose tracks have different years show none.

## Why it is built this way

Findings from probing macOS 26.7 (`probe/` has the throwaway programs):

| Path | Result on E-AC-3 JOC |
|---|---|
| AudioToolbox `AudioConverter`/codec `ec-3` | 5.1 bed only. The decoder offers at most 8 ch LPCM. No `ec+3` (JOC) decoder is registered. |
| `AVAssetReader` → 7.1.4 LPCM | 5.1 bed only (heights silent). |
| `AVSampleBufferAudioRenderer` | 5.1 bed only. Rejects `ec+3` format descriptions (`fmt?`). |
| **`AVPlayer`** (MP4 or HLS) | **Objects rendered.** Control: the same audio re-encoded as plain 5.1 E-AC-3 leaves Lrs/Rrs and all four tops silent. |

So only AVPlayer reaches Apple's Atmos renderer, and AVPlayer can't open MKV. The
player therefore presents the MKV to AVPlayer as an HLS VOD stream of
fragmented-MP4 segments, served from `127.0.0.1`:

```
MKV ─libavformat demux─▶ Segmenter ─fMP4 segments (stream copy)─▶ HLSServer (localhost HTTP)
                                                                     │
                     7.1.4 device ◀─ Apple Atmos renderer ◀─ AVPlayer ┘
```

- **Segment boundaries** come from the MKV Cues (keyframe index), grouped into
  segments of about 6 s, so `#EXTINF` durations are exact and seeking anywhere is instant.
  For each request the segmenter seeks, collects that segment's packets, and writes
  `moof`+`mdat` itself (≈5 ms per segment). The init segment (`moov`) comes from
  libavformat's mp4 muxer, which builds `avcC`/`hvcC`/`dec3`.
- **Still pictures and short videos in MKV.** Seeks normally go by the video track. Past its last
  indexed keyframe (or with only one, as when a cover is stored as video), FFmpeg's seek can
  report success but land near the end of the file, so PlayAtmos seeks by the audio track there.
- **dec3 JOC fix.** For E-AC-3 with a 7.1 bed (dependent substream), libavformat
  omits the JOC extension from `dec3`. ffmpeg's own `-c copy` to MP4 has the same
  problem. AVPlayer then plays the bed only, and height objects fold into the fronts.
  PlayAtmos appends the extension. The complexity index (object count) is not exposed by
  libavformat, so it is set to 16 (heuristic; verified to work).
- **hev1 fix.** HEVC with in-band parameter sets (`hev1`) gets a full `hvcC`,
  because AVFoundation needs one.
- **Missing audio** (starting after the video, as in some web releases; gaps; ending before the
  video): AVPlayer won't start until every track has data and would skip the opening, and it
  stops where one track ends. So missing audio is filled: with silent frames in the source's
  format (E-AC-3, AC-3, AAC) when it is passed through, with digital silence when it is
  decoded. Inside the audio only being off by 100 ms or more counts as a gap, since some files'
  timestamps wander over unbroken sound. Files are also analyzed for up to 30 s at open, so
  late-starting Atmos tracks are still recognized.
- **MPEG-TS:** H.264/HEVC packets with start codes and AAC with ADTS headers are converted to
  what MP4 needs.
- **Audio track choice:** E-AC-3 JOC always wins. Otherwise lossless (TrueHD, DTS-HD MA,
  FLAC, PCM) > E-AC-3 > AC-3 > AAC.
- **Non-Apple codecs** (TrueHD, DTS, FLAC, PCM, Opus …) are decoded by libavcodec and
  re-encoded per segment to ALAC (bit-exact, sample-accurate across segment boundaries).
  These are bed-only (see below). In Matroska, TrueHD frames are laced (about 20 access
  units per block, only the first timestamped), so access units are counted and their
  positions fitted to all lace timestamps of the segment; rounding each ms timestamp on
  its own would put some segments one access unit (40 samples) off.
- **Files with height channels** (WAV or WavPack: 7.1.4, such as those made by `tools/atmos2wav.sh` and
  `tools/adm2wv.py`, or 5.1.4) go to AVPlayer as 12-channel 24-bit PCM, channel for channel, since ALAC
  can't carry the heights. The surrounds of 5.1.4 play at the sides; the backs are silent. 12- and
  10-channel files without channel labels are taken to be in film order (L R C LFE Ls Rs, then the backs
  if there are any, then the front and rear tops), as Dolby's tools and 2L write them. A file that is
  labeled wrongly plays wrongly. Other height layouts (e.g. 7.1.2) lose their heights.
- **Seeking in WavPack:** FFmpeg has no index for `.wv` files and reads everything before the
  target (7–21 s in a whole album on a network share). PlayAtmos finds the block by bisection on
  the block headers, which hold sample positions, and adds it to FFmpeg's index: about 0.3 s.
- **Folder albums** are one HLS stream: a segment that spans a track boundary is filled from
  both files, by sample position, before encoding, so AVPlayer never sees a join.
- **TrueHD Atmos via the Dolby Reference Player (optional).** If Dolby's
  [Reference Player](https://professional.dolby.com/product/media-processing-and-delivery/drp---dolby-reference-player)
  (DRP) is installed, its decoder renders TrueHD Atmos to 7.1.4. DRP is not bundled or
  required: PlayAtmos runs DRP's own `gst-launch-1.0` with its Dolby GStreamer plugins as a
  separate process (DRP is x86_64, so under Rosetta), TrueHD in on stdin and PCM out on
  stdout, and hands AVPlayer the result as 12-channel 24-bit PCM (`ipcm` with a `chnl`
  7.1.4 layout), which AVPlayer plays discretely to a 7.1.4 device. DRP's Atmos
  presentation only starts at the very beginning of a stream: it refuses every later major
  sync, and splicing the stream's start onto a later point decodes to silence. So one DRP
  process decodes continuously from the start (about 21× real time) into a window of
  rendered audio from ~2 min behind to 40 s ahead of the latest request (≈280 MB).
  Segments it hasn't reached yet are served at once as the lossless 7.1 bed in the same
  12-channel format (heights silent), and AVPlayer's forward buffer is capped at 15 s, so
  after a jump ahead Atmos takes over after roughly *jump ÷ 21 + 15 s*. A jump back past
  the window restarts the decode from the start. Where the stream has a hole that puts the sound
  40 ms or more off, silence is inserted to keep the rest in sync. DRP's output order (sides before rears)
  is reordered to the ISO order the `chnl` box declares.
- **Video AVFoundation can't decode** (VC-1, MPEG-4 Part 2/XviD, MPEG-2 …) is decoded by
  libavcodec and re-encoded per segment to H.264 with the VideoToolbox hardware encoder
  (about 0.25 bits/pixel/frame: ~12 Mb/s for 1080p24, 2 Mb/s minimum). Segments are cut at
  the display time of the boundary keyframes, so joins are frame-exact even for AVI files
  with B-frames. 1080p VC-1 converts at roughly 4–8× real time; a seek waits for the first
  converted segment (up to ~1.5 s). H.264/HEVC/AV1 are never re-encoded.

## Converting TrueHD Atmos discs to 7.1.4 files

`tools/atmos2wav.sh [-a N] [-m album.txt] [-w] <file.mkv> <outdir>` turns a TrueHD Atmos
rip (e.g. a music Blu-ray ripped to MKV with chapters) into 7.1.4 files without the app: it
pipes the TrueHD track through DRP (see above; macOS only) in one continuous decode and
writes `<name>.7.1.4.wv` (lossless WavPack, 24-bit, 7.1.4) and a `<name>.7.1.4.cue` sheet
with one track per chapter (cue times are rounded to 1/75 s); `-w` also cuts one WAV per
chapter (24-bit PCM, sample-exact at the chapter starts). Chapter times are taken relative
to the audio stream's first sample, which in Blu-ray rips often starts a few frames after
zero. The DRP output is level-unchanged (no DRC) and reordered to WAV's 7.1.4 channel order
(rears before sides). Each run checks the `.wv` (its length against the MKV's; height
channels not silent). An existing `.wv` is reused, so the cue/splitting step alone also
runs on Linux. A one-hour disc takes about three minutes on an Apple-silicon Mac.

Channel order: the files use the WAV standard order FL FR FC LFE BL BR SL SR TFL TFR TBL TBR
with a matching speaker mask (0x2D63F) in the WAV and WavPack headers; the mask fixes the
order by speaker bit, so the back pair always precedes the side pair. Film-order tools and
devices (L R C LFE Ls Rs Lrs Rrs …) put the sides first. Players differ in how they map
the mask: Apple Music and AVPlayer follow the output device's speaker layout from Audio MIDI
Setup, while Audirvana reads the mask's back pair as its side surrounds, so with a device
labeled in film order sides and backs come out swapped. In Audirvana that is fixed in the
output device's Audio Channels Layout by labeling outputs 5/6 as Left/Right Rear Surround and
7/8 as Left/Right Surround (side), i.e. swapped relative to the device. Check any player with
a channel-ID file before trusting it; `CAP_SERIES=1 build/capture 120` shows which Loopback
output each test tone reaches.

With `-m album.txt` (artist, album, year, extra tags and one title per chapter) `<outdir>`
is a library root: the files go into `<outdir>/<Artist - Album (Year)>/`, named
`Artist - Album`, with the cue sheet and WavPack (APEv2) tags filled in, and `album.txt` and
a `Cover.jpg` from next to it copied along. `tools/mbalbum.sh <release> <dir> [file.mkv]`
drafts that `album.txt` and `Cover.jpg` from a MusicBrainz release (curl + jq; the cover
from the Cover Art Archive) and, given the MKV, lists track lengths against chapter lengths
to catch a wrong release. Check the draft by hand (year, spelling) before converting:

    tools/mbalbum.sh <release-id-or-url> drafts/<album> <file.mkv>
    tools/atmos2wav.sh -m drafts/<album>/album.txt <file.mkv> <library-root>

### Recipe: from disc to album folder

1. **Rip the disc to MKV** with [MakeMKV](https://www.makemkv.com/) or an equivalent (not part
   of this project). Pick the title whose length and chapters match the album and tick its
   **TrueHD Atmos** audio track (it may be listed as TrueHD 7.1). Music discs often hold the
   same album several times (5.1, stereo, instrumental) with identical track lengths, so play
   a few seconds to check it is the mix you want.
2. **Check the rip**: one audio stream should say `Dolby TrueHD + Dolby Atmos`.

       ffprobe -v error -show_entries stream=index,codec_name,profile,channels -of compact <file.mkv>

3. **Draft the metadata.** Find the album on [MusicBrainz](https://musicbrainz.org/) and pick a
   release whose track count matches the MKV's chapters (for a reissue, often the original LP):

       tools/mbalbum.sh <release-id-or-url> drafts/<album> <file.mkv>

4. **Check the draft by hand**: in `album.txt` the year, the spelling and, for a reissue, a
   `COMMENT=` naming the source disc; replace `Cover.jpg` if it is small or worn.
5. **Convert** (about three minutes per hour of music):

       tools/atmos2wav.sh -m drafts/<album>/album.txt <file.mkv> <library-root>

   Look for warnings about the length or silent height channels at the end.
6. **Listen** to the `.cue` in your player, then copy the album folder to the music library.
   Keep the MKV until the copy is verified.

## Converting ADM BWF downloads to 7.1.4 files

Some labels sell Dolby Atmos albums as ADM BWF masters (one `.wav` per track, beds plus
objects with metadata). Rendering those to speakers normally takes the Dolby Atmos Renderer,
which re-renders one file at a time from its GUI (no command line or batch mode). Many music
masters, though, are a 7.1.4 mix in disguise: a 7.1 bed plus four objects parked for the whole
track at the ceiling corners, because Atmos beds stop at 7.1.2. For those the Renderer's 7.1.4
re-render is a channel copy (checked on one track: 10 of 12 channels bit-exact, L/R within
1 LSB of 24 bits), and `tools/adm2wv.py [-m album.txt] [-w] [-n] <dir or files> <outdir>`
does that copy for a whole album in about a minute: one 24-bit 7.1.4 WavPack per track (WAV
with `-w`), in the same channel order and speaker mask as atmos2wav. It reads each file's ADM
metadata (`axml` and `chna` chunks) first and writes nothing unless every file has exactly that
structure; files with moving or sized objects, a 7.1.2 bed, or gains are listed as needing the
Renderer. Disc and track numbers come from file names starting `DD_TT_`. `-m` takes the same
`album.txt` as atmos2wav (library folder, tags, Cover.jpg). `tools/auditealbum.py <xml> <dir>
[ADM folder]` drafts it from an audite.de album XML (titles as "Work: Movement", performer,
composer, label, catalog number, barcode, largest cover) and checks track lengths against the
downloaded files:

    tools/auditealbum.py https://audite.de/en/download/xml/<EAN>.xml drafts/<album> <ADM folder>
    tools/adm2wv.py -m drafts/<album>/album.txt <ADM folder> <library-root>

Per-track files cost nothing over one album-length `.wv` (measured: 0.0003% larger).

## Subtitles

Subtitles are drawn by the app over the video, not passed to AVPlayer, so the
audio/video path that Atmos depends on is untouched. (AVPlayer-based players usually
convert text subtitles to WebVTT inside the HLS stream and burn image subtitles into the
video; standalone players such as mpv and VLC draw their own, as PlayAtmos does.)

- A second, independent FFmpeg reader reads only the selected subtitle stream, from 15 s
  before to 30 s after the playhead, and re-seeks when you jump.
- Text: SubRip, ASS/SSA, WebVTT, mov_text, shown as plain text (white, dark outline,
  scaled to the picture). ASS styling and positioning are not reproduced.
- Images: PGS (Blu-ray), VobSub (DVD), DVB, drawn at their encoded position.
- Sidecar files appear as extra tracks: `.srt`, `.ass`, `.ssa`, `.vtt` and VobSub
  `.idx`/`.sub` (each language inside an `.idx` is its own track), in the video's folder
  or a `Subs`/`Subtitles` subfolder. A file belongs to the video if the folder holds only
  one video, or its name matches the video's (ignoring case and punctuation). The
  language comes from the file or a trailing name part (`.Eng.srt`, `.FR.srt`).
- Automatic choice, like the Apple TV app's "Auto", based on your preferred languages in
  System Settings: if the audio is in a language you don't use, a full subtitle track in
  your language is turned on; otherwise only a *forced* track (foreign-dialogue lines) in
  your language; otherwise none. Sidecar names like `Movie.en.forced.srt` supply the
  language and forced flag.

## What has been verified (programmatically)

Each test played through the real pipeline (`build/atmostest`) to a 12-channel
[Loopback](https://rogueamoeba.com/loopback/) virtual device configured as 7.1.4,
at 3% volume. The harness captured the device's pass-through input and measured
per-channel RMS:

- A 7.1.4 channel-check clip (E-AC-3 JOC, 5.1 bed): every step lands on exactly one of
  the 12 outputs, with >80 dB separation from the rest: L, C, R, Rs, Rrs, Lrs, Ls,
  top-rear-L, top-front-L, top-front-R, top-rear-R, LFE.
- A channel-test MKV with both TrueHD Atmos and E-AC-3 JOC (7.1 bed) tracks: the E-AC-3
  track is chosen and all 12 channels come out discretely, including the four tops.
  Without the dec3 fix, the top-front-left signal plays from L.
- Two streaming-release DD+ Atmos films (5.1 bed): in one, the top channels carry program
  sound (≈ −61 dB vs −59 dB front bed). In the other, the rears are active but there was no
  overhead sound in the scenes sampled (the same when played as a plain MP4, so it's the mix).
- Seeking to arbitrary points (50 min, 75 min …): playback starts in ≈0.3 s, then runs
  in real time with no stalls over 30 s runs across segment boundaries.
- Video frames decode at the source rate (H.264 1080p, HEVC incl. `hev1`). A/V offsets are
  identical in generated segments vs the MKV.
- TrueHD 5.1 → ALAC: bit-exact vs a direct decode, no boundary discontinuities.
  Speaker mapping: the converted ALAC, decoded by Apple's decoder, matches FFmpeg's
  decode of the source channel for channel (per-channel tones, and real DTS-HD MA
  dialogue landing in C). Test files must be checked against FFmpeg's *decode*: some
  FFmpeg encoders (DTS, TrueHD) rotate the front channels of what they write.
  DTS-HD MA 192 kHz: ≈0.33 s per 6 s segment. Laced mkvmerge TrueHD (7.1 Atmos bed):
  fronts and LFE bit-exact across consecutive segment joins.
- 5.1 FLAC → ALAC: bit-identical at 48 and 96 kHz (noise) and 192 kHz (the first 18 s of an album);
  tones land on L R C LFE Ls Rs of a 7.1.4 device, the other channels stay silent.
- Folder albums (WavPack, FLAC, WAV; stereo, 5.1 and 7.1.4; 48 and 96 kHz): noise cut into 12
  tracks of awkward lengths, down to one sample, plays back bit-identical to the uncut original,
  read in order and after cold jumps.
- 7.1.4 WAV and WavPack: generated segments bit-exact (24-bit) against FFmpeg's decode of the
  source, 48 and 96 kHz; the channel-check WAV plays all 12 channels discretely.
- TrueHD Atmos via DRP: 12-channel PCM over HLS plays every channel of the 7.1.4 test
  tones discretely (~90 dB separation). Segments served by the continuous decode are
  bit-exact (24-bit) against DRP's own decode of the whole stream, after jumps forward and
  back; bed stand-ins are bit-exact against FFmpeg's decode, each at its exact position.
  On a TrueHD Atmos concert all four heights carry program sound, and after a 10-minute
  jump the bed played for 44 s before Atmos took over, with no stalls.
- Converted video (VC-1, XviD): every frame compared with a direct decode of the
  source (48–56 dB PSNR), even timing across segment joins.
- The app itself opens a file and logs `Atmos recognised by AVPlayer` (AVPlayer reports
  the `ec+3` format list). The window subtitle shows the same.
- Subtitles: SubRip cue times match `ffmpeg`'s extraction to the millisecond, including
  after large forward and backward jumps. A video frame stamped at 10.010 s is on screen
  at player time 10.013–10.017 s, so cues follow the picture. Sidecar `.srt` (UTF-8,
  italics stripped) and a PGS sample from FFmpeg's test suite decode and draw correctly.
  In the app, a forced track is auto-selected and its line appears at the right time.

- Queue: an E-AC-3 JOC file played as the second item steps through all 12 channels discretely, and
  a TrueHD Atmos file in second place is served as Atmos from its first segment.

## Testing on your own system

1. **Speaker placement by ear.** Play a 7.1.4 channel-check clip and confirm each physical
   speaker in turn. The automated tests check device channels, not what is wired downstream.
2. **Output device choice.** Apple renders to the device's speaker configuration. Open
   Audio MIDI Setup → *Configure Speakers…* and set the device (or aggregate device) to 7.1.4.
   A device whose channels report *unknown* labels won't get correct placement.
3. **Lip sync.** Virtual devices and multiple USB interfaces add latency that AVPlayer can
   only compensate as far as the devices report it.
4. **Automated check.** `build/atmostest play <file> <seekSec> <seconds> [volume] [deviceUID]`
   captures a Loopback-style device's pass-through. The built-in default UID is specific to
   the development machine, so pass your own (list UIDs with `system_profiler SPAudioDataType`
   or Audio MIDI Setup).

## Limitations

- **TrueHD Atmos objects need the Dolby Reference Player.** No Apple or libavcodec decoder
  handles them. If the MKV also has an E-AC-3 JOC track, that track is used (real Atmos).
  Otherwise, with DRP installed, objects are rendered to 7.1.4 (see above); after a jump
  ahead (or back past the decoded window) the 7.1 bed plays until the decoder catches up,
  and the first file opened after installing DRP waits ~15 s once while DRP's plugin
  registry is built. Rendering is always to 7.1.4, whatever the output device. Without
  DRP the TrueHD bed plays losslessly as 5.1. DRP's license terms for this use are not
  established; it is never bundled. `PLAYATMOS_DRP=0` disables it,
  `PLAYATMOS_DRP=<path to the .app>` points to a non-standard install. The open-source
  route to TrueHD objects would be
  [truehdd](https://forum.doom9.org/archive/index.php/t-186454.html) (decoder → Dolby
  Atmos Master Format) plus [Cavern](https://cavern.sbence.hu/cavern/downloads.php)
  (renderer).
- Bed-only fallback is 5.1. ALAC's 8-channel layout is "7.1 wide" (front Lc/Rc), so true
  7.1 can't be carried; FLAC in HLS played silent in testing. Front channels and LFE pass
  through bit-exact; 7.1 side + rear surrounds (and a 6.1 back centre) fold into the 5.1
  surrounds at −3 dB each.
- The output device keeps its sample rate; macOS converts files with another one.
- DTS:X objects are not rendered (DTS core / MA decoded as a bed).
- Queue: there is a short gap between items (each is opened afresh; use a folder or cue sheet for
  gapless albums), it is forgotten on quitting, and its
  items can't be reordered. Films show no track list in the window, only in the menu.
- No audio track menu (the best audio track is chosen automatically).
- Subtitles: ASS styling isn't rendered (plain text only; libass would be needed), and
  sidecar subtitle files must be UTF-8.
- Video: H.264, HEVC and AV1 (AV1 needs hardware support) pass through; anything else is
  converted to H.264 (a second-generation encode, not bit-exact). Dolby Vision profile 5
  is not handled specially.
- If the video starts after the audio, the sound before the first picture is skipped.
- MKVs without Cues fall back to a fixed 6 s grid with approximate `#EXTINF`.

## Layout

- `src/Segmenter.[hm]`: demux, track choice, segment index, init/media segment writer, ALAC and
  H.264 fallbacks
- `src/AudioDecoder.[hm]`: sample-exact audio decoding and downmix, packet selection, WavPack seeking
  (shared by single files and albums)
- `src/Album.[hm]`: a folder of tracks as one timeline, and the reader for its tracks
- `src/DRPStream.[hm]`: continuous TrueHD Atmos decode by the Dolby Reference Player
  (`PLAYATMOS_DRP_DEBUG=1` logs each segment request as Atmos or bed)
- `src/FileInfo.[hm]`: tags, year, cover art and the File ▸ Info report
- `src/MP4Boxes.[hm]`: MP4 box writer, `hvcC` and `dec3` repairs
- `src/Packets.h`: small FFmpeg helpers these files share
- `src/Tracks.[hm]`: cue sheet reader, tracks (cue sheet or chapters) and their grouping into works
- `src/TrackList.[hm]`: the track list, in the player window and on an album's page
- `src/Library.[hm]`: the library's folders, the scan for albums and their index
- `src/Films.[hm]`: title, year, format and picture of a film for the library
- `src/Posters.[hm]`: film posters from TMDB
- `src/LibraryWindow.[hm]`: the library's window (covers, search, sorting)
- `src/AlbumPage.[hm]`: the page of one album in the library
- `src/PlayerBar.[hm]`: the bar along the bottom of the library
- `src/HLSServer.[hm]`: minimal keep-alive HTTP server on 127.0.0.1
- `src/Subtitles.[hm]`: subtitle reader/decoder and the overlay view
- `src/main.m`: AppKit app (AVPlayerView, menus, drag and drop, queue, output device and subtitle menus).
  Test hooks: `PLAYATMOS_VOLUME`, `PLAYATMOS_SEEK=<sec>`, `PLAYATMOS_TRACK=<n>`, `PLAYATMOS_QUIT=<sec>`,
  `PLAYATMOS_PREFS=<suite>` (separate settings; runs with `PLAYATMOS_VOLUME` or `PLAYATMOS_STRESS` otherwise keep none), `PLAYATMOS_SNAPSHOT=<png>`
  (renders the subtitle overlay 3 s after start, plus the whole window as
  `<name>-window.png`; AVKit's controls come out as blank shapes), `PLAYATMOS_STRESS=<n>` (n random
  seeks/skips/subtitle switches and one reopen, then quit)
- `tools/atmostest.m`: `info` prints the File ▸ Info report, `tracks` the cue sheet or chapter tracks, `check` is a one-line
  silent health check, `library` and `movies` scan folders into an index and list it, `dump` writes segments to disk, `play` plays through AVPlayer and captures
  per-channel RMS (`CAP_SERIES=1` for a 1 s time series). Pass your device UID as the
  6th argument.
- `tools/heighttest.py`: checks that every channel of 7.1.4 and 5.1.4 files goes to its own speaker (offline)
- `tools/librarytest.py`: checks how the library finds albums and films and follows changes (offline)
- `tools/queuetest.py`: checks the queue, the track list, "last played", the library window, its player bar and album pages in a scratch copy of the app
  (silent, about half a minute)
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
- `tools/adm2wv.py`: ADM BWF albums that are a plain 7.1.4 mix → tagged 7.1.4 WavPack per track
- `tools/auditealbum.py`: drafts the same album metadata and cover from an audite.de album XML
- `tools/makeicon.m`: draws the app icon; `build.sh` turns it into `AppIcon.icns`
- `probe/`: the investigation programs behind the table above

The code is Objective-C built with plain clang (no Xcode project). Most of it works
directly with FFmpeg's C API, which is simplest from C/Objective-C.

## License

GPL-3.0 (see `LICENSE`). The app links against FFmpeg's libraries; Homebrew's FFmpeg build
includes GPL components.
