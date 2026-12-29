# Tagging music for PlayAtmos

PlayAtmos reads tags and never changes them. It shows what is there and has simple fallbacks for what is
missing, but it doesn't guess: inconsistent spellings, missing album artists or wrong years are best corrected
in the tags, with a tag editor. This page says what a well-tagged album looks like.

## Every album

- **One album per folder, in one format.** If a folder has several file types, they are taken to be the same music,
  and only one type is used. Keep other versions (stereo, 5.1, 7.1.4) in folders of their own; the library groups them.
- **Folder name:** `Artist - Album (Year)`. The year in brackets is used if the tags have none or the tracks differ, and the folder's name
  stands in for a missing album title.
- **Cover:** embedded, or an image in the folder named `cover`, `folder` or `front` (`.jpg` or `.png`). With both, the one in the
  folder wins unless it has fewer pixels.
- **Artist:** the performers, separated by `;` if there are several. A composer belongs here only if they also perform.
- **Year:** the album's first release rather than the reissue's. `ORIGINALDATE` wins over `DATE`. Use the same year on every track.
- **Composer:** on every track of a classical album; several names are separated by `;`. Other music doesn't need it.
- **Titles of classical works:** `Work: Movement`, for example `Quartet No. 9: I. Allegro`. Neighboring tracks are
  grouped under the work if the text before the colon is exactly the same.

## One file per track: FLAC, WavPack, DSF

| Tag | |
|---|---|
| `TITLE` | else the file's name, without the number |
| `ARTIST` | the track's performers |
| `ALBUMARTIST` | the same on every track; without it, an album whose tracks have different artists is listed under "Various Artists" |
| `ALBUM` | the same on every track |
| `TRACKNUMBER` | if it is missing or repeated on any track, the file names decide the order of all: start them with `01`, `02`, … |
| `DISCNUMBER` | if several discs share a folder |
| `DATE` or `ORIGINALDATE` | |
| `COMPOSER` | for classical music |

These are the names in FLAC and WavPack files. DSF files have ID3 tags, for which tag editors show similar names.

All tracks need the same sample rate and channel layout; otherwise the folder can't be played as an album.

## One file per track: WAV

The same applies, but WAV is the weakest format for tags. Its basic kind (RIFF INFO), as written by FFmpeg, holds title,
artist, album, track and date, but not album artist, disc or composer. WavPack is just as lossless and holds them all.

Composers can be given in a text file `album.txt` in the folder instead, also for the other formats:

```
COMPOSER.01-04=Ludwig van Beethoven
COMPOSER.05=Franz Schubert
```

The numbers count the tracks in playing order. `COMPOSER=…` with one name is for all tracks without one. In a folder of
tracks, PlayAtmos reads nothing but the composers from this file.

## One file per album, with a cue sheet

The cue sheet has the same name as the audio file (`Album.wv`, `Album.cue`) and names only that file. What it says wins over
the file's tags.

```
REM DATE 1984
PERFORMER "Some Quartet"
TITLE "Late Quartets"
FILE "Album.wv" WAVE
  TRACK 01 AUDIO
    TITLE "Quartet No. 9: I. Allegro"
    SONGWRITER "Ludwig van Beethoven"
    INDEX 01 00:00:00
```

- `SONGWRITER` is the composer. It should stand under each `TRACK`: a list of names for the whole album doesn't say who wrote what.
- Without a `PERFORMER` at the top, the file's `ALBUMARTIST` is used, or else its `ARTIST`.
- A `PERFORMER` under a `TRACK` is needed only if it differs from the album's.
- Save the sheet as UTF-8.

`tools/atmos2wav.sh` writes albums in this form; see [converting.md](converting.md).

## SACD disc images

Titles, artists and composers come from the text on the disc, if it has any; PlayAtmos doesn't read tags or a cue sheet
for an `.iso`. What you can add is the cover and the folder's name. Its year wins over the disc's, which for a
reissue is that of the SACD. The library doesn't list these images yet.

## Sets of several discs

Either one folder with `DISCNUMBER` on every track, or a folder for each disc, side by side:

```
Artist - Album (1984)/
  Cover.jpg
  Disc 1/
  Disc 2/
```

Give all discs the same `ALBUM`; an ending such as "(Disc 1)" is ignored. The library shows them as one album.
