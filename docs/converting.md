# Converting to 7.1.4 files

Command-line tools that turn Atmos music into 7.1.4 WavPack or WAV files, for PlayAtmos or any
other multichannel player. They work without the app. Back to the [README](../README.md).

## Converting TrueHD Atmos discs to 7.1.4 files

`tools/atmos2wav.sh [-a N] [-m album.txt] [-w] <file.mkv> <outdir>` turns a TrueHD Atmos
rip (e.g. a music Blu-ray ripped to MKV with chapters) into 7.1.4 files without the app: it
pipes the TrueHD track through the
[Dolby Reference Player](internals.md#truehd-atmos-via-the-dolby-reference-player) (DRP; macOS only) in one continuous decode and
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
to catch a wrong release. From a disc with several mixes it takes the tracks marked as Atmos;
`-d` picks one disc of a box, `-t A-B` a range of tracks, and `-o <release>` takes album title,
year and cover from the original release. `ARTIST` gets the performers only; composers have their
own lines (`COMPOSER`). Several artists are separated by `;`, which becomes a comma in folder and
file names. The recipe below shows both commands in use.

Some discs have a short, near-silent chapter before the first or after the last track. Such a
chapter gets the title `-` in `album.txt` (`mbalbum.sh` does this for surplus chapters under
15 s) and is trimmed off; the tracks are numbered without it.

`tools/wavcompare.py <album folder> <old folder>` compares a finished album with an older set of
7.1.4 WAVs, 8 s of every track: same audio, same audio with sides and rears swapped, or different.

## Recipe: from disc to album folder

1. **Rip the disc to MKV** with [MakeMKV](https://www.makemkv.com/) or an equivalent (not part
   of this project). Pick the title whose length and chapters match the album and tick its
   **TrueHD Atmos** audio track (it may be listed as TrueHD 7.1). Music discs often hold the
   same album several times (5.1, stereo, instrumental) with identical track lengths, so play
   a few seconds to check it is the mix you want.
2. **Check the rip**: one audio stream should say `Dolby TrueHD + Dolby Atmos`.

       ffprobe -v error -show_entries stream=index,codec_name,profile,channels -of compact <file.mkv>

3. **Draft the metadata.** Find the album on [MusicBrainz](https://musicbrainz.org/) and pick a
   release whose Atmos tracks match the MKV's chapters. If only the original LP does, use that and
   put the source disc in by hand; if the disc is there but in a box, add `-d` and `-o`:

       tools/mbalbum.sh <release-id-or-url> drafts/<album> <file.mkv>

4. **Check the draft by hand**: in `album.txt` the year, the spelling and the `COMMENT=` naming
   the source disc; replace `Cover.jpg` if it is small or worn. **Classical music needs a composer
   for every track:** with `GENRE=Classical` nothing is converted without. Give `COMPOSER=…` if one
   wrote everything, else a line for each stretch of tracks (`COMPOSER.01-05=…`, `COMPOSER.06=…`;
   `Traditional` or `Anonymous` if nobody is known). The draft fills in what MusicBrainz knows. An
   empty `GENRE` is refused for a new conversion, so that this isn't forgotten; other genres need no
   composers. For tracks bought as WAV files, PlayAtmos reads the same `COMPOSER` lines from an
   `album.txt` you put in their folder. A list for the album (`COMPOSER=A; B`) isn't enough: it doesn't say who wrote what.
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
1 LSB of 24 bits).

`tools/adm2wv.py [-m album.txt] [-w] [-n] <dir or files> <outdir>`
does that copy for a whole album in about a minute: one 24-bit 7.1.4 WavPack per track (WAV
with `-w`), in the same channel order and speaker mask as atmos2wav.

It reads each file's ADM
metadata (`axml` and `chna` chunks) first and writes nothing unless every file has exactly that
structure; files with moving or sized objects, a 7.1.2 bed, or gains are listed as needing the
Renderer. Disc and track numbers come from file names starting `DD_TT_`.

`-m` takes the same
`album.txt` as atmos2wav (library folder, tags, Cover.jpg). `tools/auditealbum.py <xml> <dir>
[ADM folder]` drafts it from an audite.de album XML (titles as "Work: Movement", performer,
composer, label, catalog number, barcode, largest cover) and checks track lengths against the
downloaded files:

    tools/auditealbum.py https://audite.de/en/download/xml/<EAN>.xml drafts/<album> <ADM folder>
    tools/adm2wv.py -m drafts/<album>/album.txt <ADM folder> <library-root>

Per-track files cost nothing over one album-length `.wv` (measured: 0.0003% larger).
