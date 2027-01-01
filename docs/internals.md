# How PlayAtmos works

Design, findings and test results. Back to the [README](../README.md); source files and test tools
are in [development.md](development.md).

## Why AVPlayer and a local HLS server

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

## Details

- **Segment boundaries** come from the MKV Cues (keyframe index), grouped into
  segments of about 6 s, so `#EXTINF` durations are exact and a seek goes straight to its segment (playback starts in ≈0.3 s).
  For each request the segmenter seeks, collects that segment's packets, and writes
  `moof`+`mdat` itself (≈5 ms per segment). The init segment (`moov`) comes from
  libavformat's mp4 muxer, which builds `avcC`/`hvcC`/`dec3`. MKVs without Cues get a fixed 6 s
  grid with approximate `#EXTINF`.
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
  re-encoded per segment to ALAC (bit-exact up to 5.1, sample-accurate across segment boundaries).
  These are bed-only, at most 5.1: ALAC's 8-channel layout is "7.1 wide" (front Lc/Rc), so true 7.1
  can't be carried, and FLAC in HLS played silent in testing. For 7.1 sources the front channels and
  LFE stay bit-exact; side and rear surrounds (and a 6.1 back center) fold into the 5.1 surrounds at
  −3 dB each.
- **TrueHD timestamps:** in Matroska, TrueHD frames are laced (about 20 access
  units per block, only the first timestamped), so access units are counted and their
  positions fitted to all lace timestamps of the segment; rounding each ms timestamp on
  its own would put some segments one access unit (40 samples) off.
- **Files with height channels** (WAV or WavPack: 7.1.4, such as those made by `tools/atmos2wav.sh` and
  `tools/adm2wv.py`, or 5.1.4) go to AVPlayer as 12-channel 24-bit PCM, channel for channel, since ALAC
  can't carry the heights. The surrounds of 5.1.4 play at the sides; the backs are silent. 12- and
  10-channel files without channel labels are taken to be in film order (L R C LFE Ls Rs, then the backs
  if there are any, then the front and rear tops), as Dolby's tools and 2L write them. A file that is
  labeled wrongly plays wrongly. Other height layouts (e.g. 7.1.2) lose their heights.
- **Output devices and 12-channel PCM** (from 7.1.4 and 5.1.4 files; measured 2026-12-26): on a 12-channel device whose channel labels are all
  *unknown*, AVPlayer renders E-AC-3 Atmos in stereo on outputs 1 and 2 and refuses 12-channel PCM
  (`fmt?`, also when switched to that device while playing). The PCM is refused as well by a configured 5.1
  device, a 7.1 DAC and a stereo display, but accepted by the MacBook's speakers. The app therefore doesn't
  predict it; it explains the error when it comes (`playbackProblem:` in main.m).
- **Seeking in WavPack:** FFmpeg has no index for `.wv` files and reads everything before the
  target (7–21 s in a whole album on a network share). PlayAtmos finds the block by bisection on
  the block headers, which hold sample positions, and adds it to FFmpeg's index: about 0.3 s.
- **SACD disc images** (`SACD.m`). FFmpeg can't read them, so PlayAtmos does. Sectors have 2048 bytes. Sector 510
  (`SACDMTOC`) has the addresses of the stereo and the multichannel area, 511 on the album's text, one sector per
  language. An area starts with its own table of contents (`TWOCHTOC`, `MULCHTOC`), with the track times in
  `SACDTRL2` and their text in `SACDTTxt`. The audio comes in frames of 1/75 s, DSD as it is or compressed with DST
  (to about 40% on the disc tried). Frames differ in size, but each has its time, so a jump finds its place by bisection.
  - FFmpeg decodes DST and turns DSD into 352.8 kHz (measured: flat to 0.001 dB at 20 kHz, images at -150 dB). A
    255-tap filter then makes 88.2 kHz of it, flat to 28 kHz. Every sample comes from the same calculation wherever a
    segment starts, so segments join exactly. Checked against a conversion made with NumPy: the difference is at
    -141 dB, the limit of 24 bits. The level isn't changed; SACDs often are about 6 dB quieter than CDs.
  - Four decoders work side by side: 0.26 s for a segment of 5.0 instead of 0.78 s.
  - FFmpeg 8.1 returns noise, without an error, for a frame that a DST area holds uncompressed. PlayAtmos turns such
    a frame into a compressed one with the same bits first. The disc tried has none; `tools/sacdtest.py` does.
  - The album starts with the first track, so the two seconds before it on the disc are left out; pauses between tracks stay.
  - A cue sheet beside the image (`tracksOfDisc` in Segmenter.m) gives names only: they are matched to the disc's tracks by
    number, and the start times stay the disc's. What the sheet lacks comes from the disc's text;
    a list of composers at the top of the sheet doesn't replace the disc's composers of single tracks.
  - Not handled: images with 2064-byte sectors, areas with 3 or 4 channels, DST frames divided into several segments
    (FFmpeg can't decode those; they are silent and logged).
- **DSF files** (`DSD.m`) go through the same conversion as SACD images, with a filter twice as long for DSD128, and so on.
  - The tracks of an album are read as one stretch of bits, across the files. If each file were converted by itself, the
    filter would meet silence at its ends, and a recording cut into tracks would have a click at every cut.
  - The last block of a file is filled up with zeros, which would be a loud pop; the header's length says where to stop.
  - Checked with random bits cut into tracks of odd lengths: every sample equals the uncut file's. Of the 58 albums tried
    (5.0 and 5.1, one of them DSD128) all could be read; a 6 s segment takes about 0.3 s over the network.
  - 2L's free test track, 5.1 as DSF and as FLAC: every channel in the same place (correlation 0.999, no shift), the DSF
    exactly 6.02 dB quieter, as DSD is by its definition of full scale. The level isn't changed.
  - In the library their sample rate counts as that of the DSD (2.8 MHz), so of an album's versions with the same
    channels the DSF one comes first.
  - Not handled: `.dff` files as albums, a click where a folder changes from DSD64 to DSD128.
- **Quad** (left, right and a back pair) goes to AVPlayer as 4-channel PCM if the output device has speakers labeled
  rear left and right (`hasRearSpeakers` in main.m, asked when an item is opened). In 5.1, the only way ALAC could carry
  it, macOS plays the back pair from the side speakers of a 7.1.4 device. The `chnl` box labels it as a back pair
  whether the file says back or side. Measured on virtual devices: 7.1.4 plays it from the rears at full level,
  a 5.1 device from the surrounds and stereo folded in, both 3 dB lower. Unlike 12-channel PCM, none refused it.
  Without rear speakers it still becomes 5.1, which keeps the level. Quad stored in a 5.1 file isn't recognized.
- **Folder albums** are one HLS stream, also if the format changes between tracks (some shops sell each work at the rate it was
  recorded in). Neighboring tracks of one format make a stretch (`stretches` in Album.m), and each stretch after the first has a
  `Segmenter` of its own; the playlist joins them with `EXT-X-DISCONTINUITY` and an init segment for each. Nothing is resampled
  before AVPlayer.
  - Measured on a 7.1.4 device at 48 kHz, with tones: from 44.1 to 96 kHz no gap over 0.5 ms, from 5.1 to stereo about 75 ms.
  - Such a folder must have one album tag and different track numbers on all tracks, else it is refused: loose files, or
    the same music in two formats, would pass for an album. No more than 32 stretches, since each keeps files open.
  - In the library its channels, sample rate and bit depth are averages by length, so that among versions it comes after one
    that is all in the higher format and before one all in the lower. The player shows the format of the current track.
- `5.1` and `5.1(side)` count as the same format: many albums mix the two labels, and both are decoded to the same channels.
- Within a stretch a segment that spans a track boundary is filled from
  both files, by sample position, before encoding, so AVPlayer never sees a join.

## TrueHD Atmos via the Dolby Reference Player

Optional. If Dolby's
[Reference Player](https://professional.dolby.com/product/media-processing-and-delivery/drp---dolby-reference-player)
(DRP) is installed, its decoder renders TrueHD Atmos to 7.1.4. It is not bundled or required.

**Data path.** PlayAtmos runs DRP's own `gst-launch-1.0` with its Dolby GStreamer plugins as a
separate process (DRP is x86_64, so under Rosetta), TrueHD in on stdin and PCM out on stdout. AVPlayer
gets the result as 12-channel 24-bit PCM (`ipcm` with a `chnl` 7.1.4 layout), which it plays
discretely to a 7.1.4 device. DRP's output order (sides before rears) is reordered to the ISO order
the `chnl` box declares.

**One continuous decode.** DRP's Atmos presentation only starts at the very beginning of a stream: it
refuses every later major sync, and splicing the stream's start onto a later point decodes to silence.
So one DRP process decodes continuously from the start (about 21× real time) into a window of rendered
audio from ~2 min behind to 40 s ahead of the latest request (≈280 MB).

**After a jump.** Segments the decode hasn't reached yet are served at once as the lossless 7.1 bed in
the same 12-channel format (heights silent), and AVPlayer's forward buffer is capped at 15 s. So Atmos
takes over after roughly *jump ÷ 21 + 15 s*. A jump back past the window restarts the decode from the
start.

**Holes in the stream.** Where one puts the sound 40 ms or more off, silence is inserted to keep the
rest in sync.

**First use.** The first file opened after installing DRP waits ~15 s once while DRP's plugin registry
is built.

An open-source route to TrueHD objects would be
[truehdd](https://forum.doom9.org/archive/index.php/t-186454.html) (decoder → Dolby Atmos Master
Format) plus [Cavern](https://cavern.sbence.hu/cavern/downloads.php) (renderer).

## Video conversion

Video AVFoundation can't decode (VC-1, MPEG-4 Part 2/XviD, MPEG-2 …) is decoded by
libavcodec and re-encoded per segment to H.264 with the VideoToolbox hardware encoder
(about 0.25 bits/pixel/frame: ~12 Mb/s for 1080p24, 2 Mb/s minimum). Segments are cut at
the display time of the boundary keyframes, so joins are frame-exact even for AVI files
with B-frames. 1080p VC-1 converts at roughly 4–8× real time; a seek waits for the first
converted segment (up to ~1.5 s). H.264/HEVC/AV1 are never re-encoded.

## Subtitles

Subtitles are drawn by the app over the video, not passed to AVPlayer, so the audio/video path that
Atmos depends on is untouched. (AVPlayer-based players usually convert text subtitles to WebVTT
inside the HLS stream and burn image subtitles into the video; standalone players such as mpv and VLC
draw their own, as PlayAtmos does.) A second, independent FFmpeg reader reads only the selected
subtitle stream, from 15 s before to 30 s after the playhead, and re-seeks when you jump.

Text is drawn white with a dark outline, scaled to the picture; images at their encoded position.

A sidecar file belongs to the video if the folder holds only one video, or its name matches the
video's (ignoring case and punctuation). The language comes from the file or a trailing name part
(`.Eng.srt`, `.FR.srt`); names like `Movie.en.forced.srt` also supply the forced flag. Each language
inside an `.idx` is its own track.

## Titles, years and pictures

- **Title and artist** of music come from the tags. Untagged files take "Artist - Title" from the file
  name, dropping release details such as `(DDP BD 1536 5.1.4)`.
- **Year:** from the cue sheet (`REM DATE`), the original release date or the date in the tags, or a
  year in brackets in the folder's name ("Artist - Album (1984)"), in that order. For a folder album whose
  tracks have different years it is the folder's.
- **Album artist:** wins over the artist wherever a file or folder is shown as an album; a single song shows its artist.
- **Cover art:** for music, an image named `cover`, `folder`, `front` or `albumart` in the file's own folder wins over an embedded
  picture, unless it has fewer pixels (some programs leave tiny ones). Otherwise an attached picture or image attachment; failing that, the likeliest image in the
  file's folder, in a subfolder such as `Scans` or `Artwork`, or in the folder above. Back covers,
  discs and booklets are passed over.
- **Booklets** (`bookletsOf` in Library.m) are looked for when an album's page or right-click menu is opened, in the background, and aren't in the
  index: a new one shows without a scan, and a slow share holds nothing up. Only PDFs with "booklet" in the name count, since other PDFs are often inlays or tray cards.
- **Music in the library:** a scan reads only the files' headers, four albums at a time, and later only what changed: on a
  network share about 1,200 albums took 4 minutes the first time and half a second after that.
- **Artist filter:** an artist tag often holds several names. `;` and ` / ` always separate them, so each name is a link of its own (shown with a space after the `;`, which FFmpeg leaves
  out between several `ARTIST` fields); `,` and ` & ` may
  also be part of one, so all tags of the library decide: names that never occur without each other are one link
  ("Tom Petty & The Heartbreakers"), which loses nothing, as each would show the same albums. "Brautigam, Ronald" and
  "Ronald Brautigam" are the same name, because the words are compared in any order. Different forms of a name ("Seattle Symphony", "Seattle
  Symphony Orchestra") are not matched, and "Various Artists" is no link.
- **Composer:** the names in "Composed by …" over the tracks, shown if they are the same for all, are links as well, split by the same rules but judged by the
  composers of all tracks in the library. They show every album with a track by that composer; on the page of one with other composers, too, their tracks are
  tinted unless there is a search. The names in the page's track list are links, too, but look like plain text until the mouse is over them; a click beside
  a name goes to the row as before. "Traditional" and "Anonymous" are no links, nor are names in the player's list and the queue.
- **Year and label** on an album's page are links, too. The label is `LABEL`, else `ORGANIZATION`, else `PUBLISHER` (which may be the shop), or `REM LABEL` of
  a cue sheet, which wins. `;` and ` / ` separate several; tracks or discs with different labels give all of them. Names are compared as in a search, ignoring
  capitals, accents and punctuation; other forms of a name are not matched.
- **Versions of an album** are grouped if they have the same title (ignoring case, accents and punctuation), a name in
  common in their artists (or both "Various Artists"), as many tracks, and lengths within 40 s. In a library
  of 1,272 albums that gave 44 groups, none of them wrong. A search or an artist filter shows the first version that fits it,
  so `5.1` finds the 5.1 one behind a 7.1.4 album, and prefers one that can be reached now. Which one is primary and which ones were removed from their group
  is kept in `versions.plist` beside the index, by path: the choice is lost if a folder is renamed.
- **Films in the library:** title and year come from the file's name, or from the folder's if the
  file's has no year. The picture is a poster beside the film (named after it, or `poster`, `cover`,
  `folder`, `front`) or the embedded cover, otherwise one from TMDB if that is set up, otherwise a
  still from the film. Samples, trailers and extras are left out, going by their names and sizes.
- **Format line** (`audioBrief`), the same on the card, in the player bar, under the window's title and in
  Info: what is heard, the codec, then sample rate and bit depth (lossless) or bitrate (lossy). `7.1 → 5.1`
  is a source mixed down, `Atmos bed only, 5.1` TrueHD Atmos without DRP. How the audio is served is only in Info.
- **Films while playing** have the title and year of the library; the window's title is the file name.
- **Works:** neighboring tracks whose titles share the text before a colon ("Quartet No. 9: I.
  Allegro") are grouped under that work in the track list. Movements are indented under
  their work; on an album with works, a piece of one track looks like a work's heading (bold, same place), so that it
  doesn't seem to belong to the work before it. Track numbers stay in one column.
- **Composers** come from the `COMPOSER` tag, or `SONGWRITER` in a cue sheet (for a track or the album), which
  wins. Without a tag nothing is shown; the genre isn't guessed. Several names are separated by semicolons (a
  comma may be part of a name); dates of birth and death in brackets are left out. One composer for the whole
  album is named once, over the tracks. If they differ, the name stands on the line of each work and
  single piece (of each movement if those differ), also when it repeats: a gap would look like a missing name. A long
  title is cut before the name is. A list in the tag of a
  one-file album doesn't say who wrote which track, so it is only searched and shown in Info; `SONGWRITER` under
  each `TRACK` of the cue sheet places the names. For a folder of tracks they can stand in its `album.txt` instead
  of the tags, which saves rewriting large WAVs: `COMPOSER.01-05=…` (tracks counted in playing order, or as the
  disc's chapters if the file lists the first ones as left out, `01 -`; wins over a tag) and `COMPOSER=…` for all without a name.
  Films show a composer only in Info.

## What has been verified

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
- The app itself opens a file and logs `Atmos recognized by AVPlayer` (AVPlayer reports
  the `ec+3` format list). If it doesn't, the window subtitle and the player bar say so.
- Subtitles: SubRip cue times match `ffmpeg`'s extraction to the millisecond, including
  after large forward and backward jumps. A video frame stamped at 10.010 s is on screen
  at player time 10.013–10.017 s, so cues follow the picture. Sidecar `.srt` (UTF-8,
  italics stripped) and a PGS sample from FFmpeg's test suite decode and draw correctly.
  In the app, a forced track is auto-selected and its line appears at the right time.
- Queue: an E-AC-3 JOC file played as the second item steps through all 12 channels discretely, and
  a TrueHD Atmos file in second place is served as Atmos from its first segment.
