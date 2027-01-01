# Tagging music for PlayAtmos

PlayAtmos reads tags and never changes them. It shows what is there and has simple fallbacks for what is
missing, but it doesn't guess: inconsistent spellings, missing album artists or wrong years are best corrected
in the tags, with a tag editor. This page says what a well-tagged album looks like.

## Every album

- **One album per folder, in one file type.** If a folder has several file types, they are taken to be the same music,
  and only one type is used. Keep other versions (stereo, 5.1, 7.1.4) in folders of their own; the library groups them.
- **Folder name:** `Artist - Album (Year)`. The year in brackets is used if the tags have none or the tracks differ, and the folder's name
  stands in for a missing album title.
- **Cover:** embedded, or an image in the folder named `cover`, `folder` or `front` (`.jpg` or `.png`). With both, the one in the
  folder wins unless it has fewer pixels.
- **Booklet:** a PDF in the album's folder with "booklet" in its name, such as `booklet.pdf`. Other names and subfolders such as `Artwork`
  are not searched. For a set of discs, put it in the folder that holds the discs' folders; one in a disc's folder is found as well.
- **Artist:** the performers, separated by `;` if there are several. A composer belongs here only if they also perform.
- **Year:** the album's first release rather than the reissue's. `ORIGINALDATE` wins over `DATE`. Use the same year on every track.
- **Label:** the record label, not the shop, in one spelling: "Chandos" and "Chandos Records" are two labels to PlayAtmos (only capitals don't matter).
  Several are separated by `;`. Optional.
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
| `LABEL` | else `ORGANIZATION`, else `PUBLISHER` (some shops put their own name there) |
| `COMPOSER` | for classical music |

These are the names in FLAC and WavPack files; `Album Artist`, `Track` and `Disc` work as well. DSF files have ID3 tags, for which tag editors show similar names.

The tracks may have different sample rates or channel layouts: some shops sell albums with each work as it was recorded, and they
are best left like that. The folder is then played as an album only if every track has the same `ALBUM` tag and a track number (with
the disc number) of its own. Otherwise it could be a mere collection of files, or the same music twice.

## One file per track: WAV

The same applies, but WAV is the weakest format for tags. Its basic kind (RIFF INFO), as written by FFmpeg, holds title,
artist, album, track and date, but not album artist, disc, label or composer. WavPack is just as lossless and holds them all.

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
REM LABEL "Some Label"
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

An `.iso` can't be tagged, so its tags are a cue sheet beside it. Each image has a folder of its own:

```
Artist - Album (Year)/
  Album.iso       never changed
  Album.cue       the tags; the same name as the image
  cover.jpg
  Album.sha256    optional: shows later whether the image is still intact
  booklet.pdf     optional
```

```
REM DATE 1984
REM LABEL "Some Label"
PERFORMER "Some Quartet"
TITLE "Late Quartets"
FILE "Album.iso" BINARY
  TRACK 01 AUDIO
    TITLE "Quartet No. 9: I. Allegro"
    SONGWRITER "Ludwig van Beethoven"
    INDEX 01 00:00:00
```

- The rules are those for cue sheets above. `FILE` names the image itself, with `.iso`.
- **What the sheet says wins; what it leaves out comes from the text on the disc**, if there is any. So a sheet can correct
  just a few things. The year is the sheet's, else that in the folder's name, else the disc's, which for a reissue is that of the SACD.
- **Track numbers matter, times don't.** Names are matched to the disc's tracks by number, and the tracks start where the
  disc says. Every track still needs an `INDEX 01` line, but its time may be wrong.
- A sheet without tracks is fine, too: its artist, and its composer if it is a single name, are then for the whole disc.
- Tracks are those of the multichannel version if the disc has one, else of the stereo one.
- **Info** (⌘I) names the sheet in use, and says so if its number of tracks isn't the disc's.
- PlayAtmos doesn't read the checksum. The album's page has a button that opens the booklet.

Open the image, its cue sheet or the folder: all three play the same. The library lists the image under the sheet's names; a folder with
several images is in its list of problems instead.

**An album of two or more discs** has a folder for each disc in the album's folder:

```
Artist - Album (Year)/
  Disc 1/
    Album.iso
    Album.cue
    cover.jpg
  Disc 2/
    Album.iso
    Album.cue
    cover.jpg
  booklet.pdf
```

- The library shows them as one album if the sheets have the same `TITLE`; an ending such as "(Disc 1)" is ignored.
- Give the sheets the same `PERFORMER` and `REM DATE` at the top, too. If they differ, the album has "Various Artists" or no
  year. Who plays on one disc only goes under its tracks.
- Track numbers start at 01 on each disc.
- Put the cover in each disc's folder. One in the album's folder is found as well, but **Look for Changes** doesn't notice
  when it is replaced.
- The discs play one after the other, with a short gap between them.

## Sets of several discs

Either one folder with `DISCNUMBER` on every track, or a folder for each disc, side by side:

```
Artist - Album (1984)/
  Cover.jpg
  Disc 1/
  Disc 2/
```

Give all discs the same `ALBUM`; an ending such as "(Disc 1)" is ignored. The library shows them as one album.
