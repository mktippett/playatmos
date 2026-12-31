#import "Segmenter.h"
#import "Packets.h"
#import "Album.h"
#import "AudioDecoder.h"
#import "DRPStream.h"
#import "FileInfo.h"
#import "MP4Boxes.h"
#import "SACD.h"
#include <fcntl.h>
#include <libavutil/intreadwrite.h>
#include <libswscale/swscale.h>
#include <unistd.h>

// ---------------------------------------------------------------------------
// Tunables
static const double kTargetSegmentSeconds = 6.0;
// Constant presentation offset added to every output timestamp.  Decode
// timestamps of video are synthesised from sorted PTS, so PTS must lead DTS
// by at least the B-frame reorder depth for composition offsets to stay >= 0.
static const int64_t kPresentationOffsetUs = 500000;

static int cmp_i64(const void *a, const void *b) { int64_t x = *(const int64_t *)a, y = *(const int64_t *)b; return (x > y) - (x < y); }

// ---------------------------------------------------------------------------
typedef struct {
    int st;              // input stream index (-1 if absent)
    AVRational tb;       // input time base
    uint32_t trackID;    // output track id (from generated moov)
    uint32_t timescale;  // output media timescale (from generated moov)
    int frameSize;       // audio samples per packet when constant (0 otherwise)
} Track;

@implementation Segmenter {
    NSString *_path;
    NSString *_coverFile;  // folder image used as cover art, nil when embedded or none
    AVFormatContext *_fmt;
    Track _v, _a;
    // Stream whose index (Matroska Cues) drives segment boundaries and seeking:
    // the main video stream even when its codec can't be played, because Cues
    // usually cover video only — seeking on audio would scan from the file start.
    int _idxSt;
    int64_t *_starts;     // segment start times in microseconds; _starts[_nseg] = INT64_MAX
    NSUInteger _nseg;
    NSData *_init;
    NSCache<NSNumber *, NSData *> *_cache;
    NSString *_playlist;
    // Fallback for audio AVPlayer cannot take as-is (TrueHD, DTS, FLAC, PCM, ...):
    // decode with libavcodec and re-encode losslessly to ALAC (stereo or 5.1).
    BOOL _transcode;
    AudioDecoder *_dec;
    BOOL _rearSpeakers;   // the output device has some: quad uses them
    // TrueHD Atmos with the Dolby Reference Player installed: its decoder renders the
    // objects to 7.1.4, carried to AVPlayer as 12-channel 24-bit PCM ('ipcm').
    BOOL _drp;
    NSString *_drpApp;
    DRPStream *_drpStream;
    // Folder played as an album (nil for a single file).  Segments are filled from
    // whichever tracks they span; _fmt is the first track.
    Album *_folderAlbum;
    // Tracks of different formats: _folderAlbum is only the first stretch of _wholeAlbum (else the same). Each of the
    // others has a Segmenter of its own; the playlist joins them.
    Album *_wholeAlbum;
    NSArray<Segmenter *> *_later;
    double _from;         // of such a later one: when it starts, in the whole album
    BOOL _isLater;
    NSString *_audioBrief, *_audioSummary;   // of the own stretch only; the properties cover all
    CueSheet *_sheet;                    // beside a disc image: its names go before the disc's text
    NSArray<MediaTrack *> *_discTracks;  // of a disc image: the disc's times, names from the sheet or the disc
    SACDisc *_sacd;   // disc image (nil otherwise): reads itself too; _fmt only describes it
    DSDStream *_dsd;  // a single .dsf file (nil otherwise): the same
    DSFInfo _dsf;     // of it, or of the album's first track
    // The last transcoded segment has stand-in audio: the bed instead of Atmos, or silence
    // for album samples that could not be read.  Not cached, so a later request tries again.
    BOOL _standIn;
    BOOL _readFailed;   // the last collect: hit a read error twice, so its packets may be incomplete
    AVPacket *_lastKey;     // last video keyframe, shown after the video's end; NULL if the video lasts
    int64_t _videoEnd;      // (us) only valid with _lastKey
    BOOL _initializing;   // building the init segment
    AVPacket *_silence;     // one silent frame for passed-through audio (see fillAudio), or NULL
    int64_t _silenceUs, _firstAudioUs;   // its length; first real audio (or AV_NOPTS_VALUE)
    int64_t _origin;        // where the file really starts (see findOrigin)
    int64_t _end;           // the file's end according to its header
    int64_t _audioTo;       // the last collect: audio must reach this time (INT64_MIN: no matter)
    // Fallback for video AVFoundation can't decode (VC-1, MPEG-4 Part 2/XviD, MPEG-2...):
    // decode with libavcodec and re-encode each segment to H.264 with VideoToolbox.
    BOOL _vtranscode;
    AVCodecContext *_vdec;
    struct SwsContext *_sws;
    int64_t _vbitrate;
    BOOL _raCheck;     // verify keyframes in the bitstream (see isRandomAccess:)
    BOOL _vCadence;    // video packets lack display timestamps: stamp frames by frame rate
}

static void *const kSynthetic = (void *)&kSynthetic;   // AVPacket.opaque tag for filler frames
static void *const kSegStart = (void *)&kSegStart;     // first keyframe of a segment (converted video)
static void *const kSegEnd = (void *)&kSegEnd;         // first keyframe of the next segment
static int realCount(const PktList *l) { int n = 0; for (int i = 0; i < l->n; i++) n += l->p[i]->opaque != kSynthetic; return n; }

static NSError *mkerr(NSString *msg) {
    return [NSError errorWithDomain:@"PlayAtmos" code:1 userInfo:@{NSLocalizedDescriptionKey: msg}];
}

static BOOL isAtmosEAC3(const AVCodecParameters *p) {
    return p->codec_id == AV_CODEC_ID_EAC3 && p->profile == AV_PROFILE_EAC3_DDP_ATMOS;
}

static BOOL isDTSMA(const AVCodecParameters *p) {
    return p->profile == AV_PROFILE_DTS_HD_MA || p->profile == AV_PROFILE_DTS_HD_MA_X || p->profile == AV_PROFILE_DTS_HD_MA_X_IMAX;
}

static NSString *codecBrief(const AVFormatContext *fmt, const AVCodecParameters *p) {
    if (!strncmp(avcodec_get_name(p->codec_id), "pcm_", 4))
        return !strcmp(fmt->iformat->name, "wav") || !strcmp(fmt->iformat->name, "w64") ? @"WAV" : !strcmp(fmt->iformat->name, "aiff") ? @"AIFF" : @"PCM";
    switch (p->codec_id) {
        case AV_CODEC_ID_WAVPACK: return @"WavPack";
        case AV_CODEC_ID_OPUS: return @"Opus";
        case AV_CODEC_ID_VORBIS: return @"Vorbis";
        case AV_CODEC_ID_DSD_LSBF: case AV_CODEC_ID_DSD_MSBF: case AV_CODEC_ID_DSD_LSBF_PLANAR: case AV_CODEC_ID_DSD_MSBF_PLANAR: return @"DSD";
        case AV_CODEC_ID_EAC3: return @"E-AC-3";
        case AV_CODEC_ID_AC3: return @"AC-3";
        case AV_CODEC_ID_TRUEHD: return @"TrueHD";
        case AV_CODEC_ID_DTS: return isDTSMA(p) ? @"DTS-HD MA" : p->profile == AV_PROFILE_DTS_HD_HRA ? @"DTS-HD HRA" : @"DTS";
        default: return [@(avcodec_get_name(p->codec_id)) uppercaseString];
    }
}

// Score audio tracks: genuine Atmos that Apple can render wins outright.
static int audioScore(const AVStream *s) {
    const AVCodecParameters *p = s->codecpar;
    int score;
    switch (p->codec_id) {
        case AV_CODEC_ID_EAC3: score = isAtmosEAC3(p) ? 1000 : 300; break;
        case AV_CODEC_ID_AC3:  score = 200; break;
        case AV_CODEC_ID_AAC:  score = 100; break;
        // Needs decode + ALAC re-encode.  Lossless sources outrank lossy passthrough
        // (but never E-AC-3 JOC, the only format Apple renders as Atmos).
        case AV_CODEC_ID_TRUEHD: case AV_CODEC_ID_MLP: case AV_CODEC_ID_FLAC:
        case AV_CODEC_ID_DTS: case AV_CODEC_ID_ALAC:
            score = 400; break;
        default:
            if (!avcodec_find_decoder(p->codec_id)) return -1;
            score = (p->codec_id >= AV_CODEC_ID_PCM_S16LE && p->codec_id < AV_CODEC_ID_ADPCM_IMA_QT) ? 400 : 50;
    }
    score += p->ch_layout.nb_channels * 10;
    if (s->disposition & AV_DISPOSITION_DEFAULT) score += 5;
    return score;
}

+ (instancetype)segmenterWithPath:(NSString *)path error:(NSError **)error { return [self segmenterWithPath:path rearSpeakers:NO error:error]; }

+ (instancetype)segmenterWithPath:(NSString *)path rearSpeakers:(BOOL)rear error:(NSError **)error {
    Segmenter *s = [[Segmenter alloc] init];
    s->_path = path;
    s->_rearSpeakers = rear;
    NSString *msg = [s open];
    if (msg) { if (error) *error = mkerr(msg); return nil; }
    return s;
}

- (void)dealloc {
    [_drpStream stop];
    if (_vdec) avcodec_free_context(&_vdec);
    if (_sws) sws_freeContext(_sws);
    if (_silence) av_packet_free(&_silence);
    av_packet_free(&_lastKey);
    _dec = nil;   // before the stream it refers to
    if (_sacd) avformat_free_context(_fmt);
    else if (_fmt) avformat_close_input(&_fmt);
    free(_starts);
}

// Audio that comes from its own reader, on a timeline of samples from 0 on, not as packets from _fmt.
- (BOOL)readsItself { return _folderAlbum || _sacd || _dsd; }
- (int64_t)ownSamples { return _sacd ? _sacd.samples : _dsd ? _dsd.samples : _folderAlbum.samples; }
- (int)ownRate { return _sacd ? _sacd.rate : _dsd ? _dsd.rate : _folderAlbum.rate; }

// _fmt for a file that FFmpeg reads.
- (NSString *)openFile {
    // Analyse further than FFmpeg's default (~5 s): some files start their audio
    // late (e.g. at 9 s), and E-AC-3 Atmos (JOC) is only detected by decoding a frame.
    AVDictionary *oo = NULL;
    av_dict_set(&oo, "analyzeduration", "30000000", 0);   // 30 s
    av_dict_set(&oo, "probesize", "100000000", 0);         // 100 MB
    int orc = avformat_open_input(&_fmt, _path.fileSystemRepresentation, NULL, &oo);
    av_dict_free(&oo);
    if (orc == AVERROR(ENOENT)) return @"Not found. Is its disk or share connected?";
    if (orc < 0) return [NSString stringWithFormat:@"Could not open the file: %s.", av_err2str(orc)];
    if (isDSF(_path)) {   // its header says it all
        if (!readDSF(_path, &_dsf)) return @"This DSF file is damaged, or of a kind PlayAtmos can't play.";
        dsfDescribe(_fmt, &_dsf);
        if (!_folderAlbum && !(_dsd = [[DSDStream alloc] initWithPaths:@[_path] infos:&_dsf])) return @"Could not open the DSD decoder.";
        return nil;
    }
    if (avformat_find_stream_info(_fmt, NULL) < 0) return @"Could not read stream info.";
    return nil;
}

// Of a stretch after the first.
- (nullable instancetype)initWithStretch:(Album *)stretch rearSpeakers:(BOOL)rear message:(NSString **)message {
    if (!(self = [super init])) return nil;
    _isLater = YES;
    _folderAlbum = _wholeAlbum = stretch;
    _from = stretch.parts[0]->start;
    _path = stretch.parts[0]->path;
    _rearSpeakers = rear;
    return (*message = [self open]) ? nil : self;
}

- (NSString *)open {
    av_log_set_level(AV_LOG_ERROR);
    BOOL isDir = NO;
    if (!_isLater && [NSFileManager.defaultManager fileExistsAtPath:_path isDirectory:&isDir] && isDir) {
        NSString *single = nil, *e = nil;
        _wholeAlbum = [Album albumInFolder:_path single:&single message:&e];
        if (!_wholeAlbum && !single) return e;
        _folderAlbum = _wholeAlbum.stretches[0];
        _path = single ?: _folderAlbum.parts[0]->path;
    }
    NSString *problem = nil;
    if ([_path.pathExtension.lowercaseString isEqualToString:@"cue"]) {
        NSError *e = nil;
        CueSheet *c = [CueSheet sheetWithPath:_path error:&e];
        if (!c) return e.localizedDescription;
        if ([SACDisc isImage:c.audioPath]) { _sheet = c; _path = c.audioPath; }
    }
    if ([SACDisc isImage:_path]) {
        if (!_sheet) _sheet = [CueSheet sheetBesideAudio:_path];
        if ((_sacd = [SACDisc discAtPath:_path message:&problem]) && !(_fmt = [_sacd newFormat])) return @"Out of memory.";
    } else problem = [self openFile];
    if (problem) return problem;

    _v.st = -1; _a.st = -1;
    for (unsigned i = 0; i < _fmt->nb_streams; i++) {
        AVStream *st = _fmt->streams[i];
        if (st->codecpar->codec_type != AVMEDIA_TYPE_VIDEO || (st->disposition & AV_DISPOSITION_ATTACHED_PIC)) continue;
        enum AVCodecID c = st->codecpar->codec_id;
        if (c == AV_CODEC_ID_H264 || c == AV_CODEC_ID_HEVC || c == AV_CODEC_ID_AV1) { _v.st = (int)i; break; }
        if (_v.st < 0) _videoSummary = [NSString stringWithFormat:@"%s video is not supported by AVFoundation", avcodec_get_name(c)];
    }
    if (_v.st < 0) {
        for (unsigned i = 0; i < _fmt->nb_streams; i++) {
            AVStream *st = _fmt->streams[i];
            if (st->codecpar->codec_type != AVMEDIA_TYPE_VIDEO || (st->disposition & AV_DISPOSITION_ATTACHED_PIC)) continue;
            if (!avcodec_find_decoder(st->codecpar->codec_id)) continue;
            _v.st = (int)i; _vtranscode = YES;
            break;
        }
    }
    _idxSt = -1;
    for (unsigned i = 0; i < _fmt->nb_streams && _idxSt < 0; i++)
        if (_fmt->streams[i]->codecpar->codec_type == AVMEDIA_TYPE_VIDEO && !(_fmt->streams[i]->disposition & AV_DISPOSITION_ATTACHED_PIC))
            _idxSt = (int)i;
    if (_v.st >= 0) _idxSt = _v.st;
    int best = -1;
    for (unsigned i = 0; i < _fmt->nb_streams; i++) {
        AVStream *st = _fmt->streams[i];
        if (st->codecpar->codec_type != AVMEDIA_TYPE_AUDIO) continue;
        int sc = audioScore(st);
        if (sc > best) { best = sc; _a.st = (int)i; }
    }
    if (_v.st < 0 && _a.st < 0) return @"It has no video or audio that PlayAtmos can play.";

    if (_v.st >= 0) {
        AVCodecParameters *p = _fmt->streams[_v.st]->codecpar;
        _v.tb = _fmt->streams[_v.st]->time_base;
        _videoSummary = [NSString stringWithFormat:@"%s %dx%d", avcodec_get_name(p->codec_id), p->width, p->height];
        if (_vtranscode) {
            NSString *e = [self setupVideoTranscode];
            if (e) return e;
            _videoSummary = [_videoSummary stringByAppendingFormat:@" → H.264 %.1f Mb/s (hardware re-encode)", _vbitrate / 1e6];
        }
    }
    if (_a.st >= 0) {
        AVStream *st = _fmt->streams[_a.st];
        AVCodecParameters *p = st->codecpar;
        _a.tb = st->time_base;
        _a.frameSize = p->frame_size;
        AVDictionaryEntry *lang = av_dict_get(st->metadata, "language", NULL, 0);
        if (lang && lang->value[0] && strcmp(lang->value, "und")) _audioLanguage = tagString(lang->value);
        _atmosPassthrough = isAtmosEAC3(p);
        _transcode = p->codec_id != AV_CODEC_ID_EAC3 && p->codec_id != AV_CODEC_ID_AC3 && p->codec_id != AV_CODEC_ID_AAC;
        const char *prof = avcodec_profile_name(p->codec_id, p->profile);
        if (_atmosPassthrough) {
            _audioSummary = [NSString stringWithFormat:@"E-AC-3 JOC (Dolby Atmos), %d ch bed, passthrough", p->ch_layout.nb_channels];
        } else if (!_transcode) {
            _audioSummary = [NSString stringWithFormat:@"%s%s%s %d ch, passthrough", avcodec_get_name(p->codec_id),
                             prof ? " " : "", prof ? prof : "", p->ch_layout.nb_channels];
        } else {
            BOOL thdAtmos = isAtmosTrueHD(p);
            if (thdAtmos && p->sample_rate == 48000 && (_drpApp = findDRP())) _drp = YES;
            NSString *e = nil;
            _dec = [AudioDecoder decoderForStream:st as714:_drp rearQuad:_rearSpeakers message:&e];
            if (!_dec) return e;
            [self describeTranscode];
            if (_drp) {
                int64_t st0 = st->start_time != AV_NOPTS_VALUE ? st->start_time : 0;
                _drpStream = [[DRPStream alloc] initWithApp:_drpApp path:_path stream:_a.st
                                                 firstFrame:av_rescale_q(st0, _a.tb, (AVRational){1, p->sample_rate})];
            }
        }
    } else {
        NSMutableArray *names = [NSMutableArray array];
        for (unsigned i = 0; i < _fmt->nb_streams; i++)
            if (_fmt->streams[i]->codecpar->codec_type == AVMEDIA_TYPE_AUDIO)
                [names addObject:@(avcodec_get_name(_fmt->streams[i]->codecpar->codec_id))];
        _audioSummary = names.count ? [NSString stringWithFormat:@"no playable audio (file has: %@)", [names componentsJoinedByString:@", "]] : @"no audio";
    }

    _hasVideo = _v.st >= 0;
    FileTags *tags = _isLater ? nil : [[FileTags alloc] initWithFormat:_fmt path:_path];
    _title = tags.title; _artist = tags.artist; _albumArtist = tags.albumArtist; _album = tags.album; _composer = tags.composer;
    _year = tags.year ?: folderYear(_path.stringByDeletingLastPathComponent);
    _coverArt = tags.coverArt; _coverFile = tags.coverFile;
    [self describeBrief];
    _duration = _fmt->duration > 0 ? _fmt->duration / (double)AV_TIME_BASE : 0;
    if (_folderAlbum) {
        _duration = _wholeAlbum.duration;
        AlbumPart *p = _folderAlbum.parts[0];
        _album = p->album ?: _folderAlbum.folder.lastPathComponent;
        _title = _album;
        _composer = nil;
        _artist = _albumArtist = p->albumArtist ?: p->artist;
        // Tracks of different years (a compilation) have none in common: then the folder's, as in the library.
        NSMutableSet *years = [NSMutableSet set];
        for (AlbumPart *q in _wholeAlbum.parts) if (q->year) [years addObject:q->year];
        _year = years.count == 1 ? years.anyObject : folderYear(_folderAlbum.folder);
    }
    if (_sacd) {
        _title = _album = _sheet.title ?: _album ?: _path.lastPathComponent.stringByDeletingPathExtension;
        if (_sheet.performer) _artist = _albumArtist = _sheet.performer;
        _composer = _sheet.composer;
        _discTracks = [_sacd tracksNamedBy:_sheet artist:_artist];
        _year = _sheet.year ?: _year ?: _sacd.year;   // the folder's first: a reissue has the year of the disc
    }
    if (_duration <= 0) return @"File has unknown duration.";
    [self buildSegments];
    [self findOrigin];
    [self prepareSilence];
    _cache = [NSCache new];
    _cache.countLimit = 6;
    if (![self buildInit]) return @"Could not generate MP4 initialization segment.";
    NSMutableArray<Segmenter *> *later = [NSMutableArray array];
    for (NSUInteger i = 1; i < (_isLater ? 0 : _wholeAlbum.stretches.count); i++) {
        NSString *e = nil;
        Segmenter *s = [[Segmenter alloc] initWithStretch:_wholeAlbum.stretches[i] rearSpeakers:_rearSpeakers message:&e];
        if (!s) return e;
        [later addObject:s];
    }
    _later = later;
    if (_isLater) return nil;   // the first one has the names and the playlist
    [self writePlaylist];
    _fileInfo = [self describeFile];
    NSMutableArray *ch = [NSMutableArray array];
    for (unsigned i = 0; i < _fmt->nb_chapters; i++) {
        const AVChapter *c = _fmt->chapters[i];
        const AVDictionaryEntry *e = av_dict_get(c->metadata, "title", NULL, 0);
        double t = MAX(0, c->start * av_q2d(c->time_base) - _timeOrigin);
        // Skip out-of-order entries and the end marker some discs have.
        if (t >= _duration - 0.5 || (ch.count && t <= ((MediaTrack *)ch.lastObject).start)) continue;
        int n = (int)ch.count + 1;
        [ch addObject:[[MediaTrack alloc] initWithNumber:n title:e && e->value[0] ? tagString(e->value) : [NSString stringWithFormat:@"Chapter %d", n]
                                               performer:nil start:MAX(0, t)]];
    }
    if (_folderAlbum) {
        [ch removeAllObjects];
        for (AlbumPart *p in _wholeAlbum.parts) {
            MediaTrack *t = [[MediaTrack alloc] initWithNumber:(int)ch.count + 1 title:p->title
                                                     performer:[p->artist isEqualToString:_artist ?: @""] ? nil : p->artist
                                                         start:p->start];
            t.composer = p->composer;
            [ch addObject:t];
        }
    }
    _chapters = _discTracks ?: ch;
    return nil;
}

// First what is heard, then the source: sample rate and depth if it is lossless, else its bitrate.
- (void)describeBrief {
    if (_a.st < 0) {
        _audioBrief = [[_audioSummary substringToIndex:1].uppercaseString stringByAppendingString:[_audioSummary substringFromIndex:1]];
        return;
    }
    const AVStream *st = _fmt->streams[_a.st];
    const AVCodecParameters *p = st->codecpar;
    if (_sacd) { _audioBrief = [layoutBrief(&p->ch_layout) stringByAppendingString:@" · SACD · DSD64"]; return; }
    if (_dsf.bitRate) { _audioBrief = [layoutBrief(&p->ch_layout) stringByAppendingFormat:@" · DSD%d", dsdMultiple(_dsf.bitRate)]; return; }
    const BOOL atmos = _atmosPassthrough || _drp, bed = !atmos && isAtmosTrueHD(p);
    NSString *heard = layoutBrief(&p->ch_layout);
    if (atmos) heard = @"Dolby Atmos";
    else if (bed) heard = [@"Atmos bed only, " stringByAppendingString:layoutBrief(_dec.layout)];
    else if (_dec.is714) heard = p->ch_layout.nb_channels == 10 ? @"5.1.4" : @"7.1.4";
    else if (_dec && _dec.layout->nb_channels < p->ch_layout.nb_channels) heard = [heard stringByAppendingFormat:@" → %@", layoutBrief(_dec.layout)];
    NSMutableArray *f = [NSMutableArray arrayWithObjects:heard, codecBrief(_fmt, p), nil];
    const AVCodecDescriptor *cd = avcodec_descriptor_get(p->codec_id);
    const BOOL lossless = p->codec_id == AV_CODEC_ID_DTS ? isDTSMA(p) : cd && cd->props & AV_CODEC_PROP_LOSSLESS;
    const int64_t br = lossless ? 0 : streamBitrate(st);
    if (br > 0) [f addObject:[NSString stringWithFormat:@"%lld kb/s", (long long)(br + 500) / 1000]];
    else if (p->sample_rate > 0) [f addObject:[NSString stringWithFormat:@"%.4g kHz", p->sample_rate / 1000.0]];
    const int bits = p->bits_per_raw_sample ?: p->bits_per_coded_sample;
    if (lossless && !atmos && !bed && bits > 0) [f addObject:[NSString stringWithFormat:@"%d-bit", bits]];
    _audioBrief = [f componentsJoinedByString:@" · "];
}

- (NSString *)describeFile {
    if (!self.isAlbum) {
        NSString *playing = [NSString stringWithFormat:@"  Video    %@\n  Format   %@\n  Audio    %@\n  Served   as HLS, %lu segments of about %.0f s\n",
                             _videoSummary ?: @"none", _audioBrief, _audioSummary, (unsigned long)_nseg, kTargetSegmentSeconds];
        return describeMediaFile(_fmt, _path, _coverFile, _duration, _v.st, _a.st, playing);
    }
    NSMutableString *s = [NSMutableString string];
    [s appendFormat:@"Album      %@\n", _album];
    if (_artist) [s appendFormat:@"Artist     %@\n", _artist];
    NSMutableArray<NSString *> *composers = [NSMutableArray array];
    for (AlbumPart *p in _wholeAlbum.parts) [composers addObject:composerNames(p->composer) ?: @""];
    if (_discTracks) {
        [composers addObjectsFromArray:trackComposers(_discTracks, _composer)];
        while (composers.count < _discTracks.count) [composers addObject:@""];
    }
    NSString *common = commonComposer(composers, nil);
    if (common) [s appendFormat:@"Composer   %@\n", common];
    if (_year) [s appendFormat:@"Year       %@\n", _year];
    if (_sacd) [s appendFormat:@"Disc image %@\n", _path];
    if (_sheet) {
        [s appendFormat:@"Names      %@", _sheet.path.lastPathComponent];
        if (_sheet.tracks.count != _discTracks.count) [s appendFormat:@" (%lu tracks, the disc has %lu)", (unsigned long)_sheet.tracks.count, (unsigned long)_discTracks.count];
        [s appendString:@"\n"];
    }
    if (_folderAlbum) [s appendFormat:@"Folder     %@\n", _folderAlbum.folder];
    [s appendFormat:@"Duration   %@\n", hms(_duration)];
    if (_coverFile) [s appendFormat:@"Cover      %@ (from folder)\n", _coverFile];
    [s appendString:@"\nPlaying\n"];
    for (Segmenter *g in [self stretches]) {
        if (_later.count) [s appendFormat:@"  From     %@\n", hms(g->_from)];
        [s appendFormat:@"  Format   %@\n  Audio    %@\n", g->_audioBrief, g->_audioSummary];
    }
    [s appendFormat:@"  Served   as one HLS stream, %lu segments of about %.0f s\n", (unsigned long)self.segmentCount, kTargetSegmentSeconds];
    [s appendFormat:@"\nTracks (%lu)\n", (unsigned long)composers.count];
    int n = 0;
    for (AlbumPart *p in _wholeAlbum.parts) {
        NSString *by = common ? @"" : composers[(NSUInteger)n];
        [s appendFormat:@"  %2d  %@  %@%@%@  (%@)\n", n + 1, hms(p->start), p->title, by.length ? @" — " : @"", by, p->path.lastPathComponent];
        n++;
    }
    for (MediaTrack *t in _discTracks) {
        NSString *by = common ? @"" : composers[(NSUInteger)n];
        [s appendFormat:@"  %2d  %@  %@%@%@\n", ++n, hms(t.start), t.title, by.length ? @" — " : @"", by];
    }
    if (_sacd.otherArea) [s appendString:@"\nThe disc also has a stereo version, which isn't played.\n"];
    return s;
}

// A part after the last indexed keyframe longer than this gets segments of its own.
static const int64_t kMaxTailUs = 30000000;
static const int64_t kGapUs = 100000;         // audio further off than this is missing (AudioDecoder uses the same)
static const int64_t kMaxFillUs = 60000000;   // more than this isn't a gap but a damaged timestamp
// A track without packets for this long, while the other one goes on, has ended.
static const int64_t kTrackGapUs = 15000000;

// Where the data really ends, at most `end`: some files claim a much longer duration than they
// have (or were cut off), and empty segments must not be made for the rest.  Matroska only: the
// time of the last cluster in the file.  Other containers' durations come from their packets.
- (int64_t)dataEnd:(int64_t)end {
    if (strncmp(_fmt->iformat->name, "matroska", 8)) return end;
    int fd = open(_path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return end;
    int64_t size = lseek(fd, 0, SEEK_END), found = -1;
    const size_t cap = 8 << 20;
    uint8_t *b = malloc(cap);
    for (int64_t to = size; to > 0 && found < 0 && size - to < 64 << 20; to -= (int64_t)cap - 64) {
        int64_t from = MAX(0, to - (int64_t)cap);
        ssize_t n = pread(fd, b, (size_t)(to - from), from);
        for (ssize_t i = n - 32; i >= 0 && found < 0; i--) {
            if (AV_RB32(b + i) != 0x1F43B675 || !b[i + 4]) continue;
            const uint8_t *q = b + i + 4;
            q += __builtin_clz(q[0]) - 24 + 1;          // the cluster's size field
            if (q[0] == 0xBF && q[1] == 0x84) q += 6;   // checksum
            if (q[0] != 0xE7 || q[1] < 0x81 || q[1] > 0x88) continue;
            uint64_t t = 0;
            for (int k = 0; k < (q[1] & 15); k++) t = t << 8 | q[2 + k];
            if (t < INT64_MAX / 1000000) found = av_rescale_q((int64_t)t, _fmt->streams[0]->time_base, AV_TIME_BASE_Q);
        }
    }
    free(b); close(fd);
    return found >= 0 && found < end - kMaxTailUs / 5 ? found : end;
}

// When the video ends long before the audio (or is a still picture), keep its last keyframe and
// its end time: AVPlayer stops where a track ends, and won't start in a segment without video, so
// the segments after it show that picture.  `lastKey` = the last indexed keyframe.  Returns the end
// of the audio and video, INT64_MAX if not read that far.
- (int64_t)findVideoEnd:(int64_t)lastKey {
    if (_v.st < 0) return INT64_MAX;
    const BOOL mkv = !strncmp(_fmt->iformat->name, "matroska", 8);
    int64_t end = lastKey;
    AVPacket *pk = av_packet_alloc();
    int64_t vEnd = INT64_MIN, bytes = 0; int n = 0, rc = 0;
    av_seek_frame(_fmt, _v.st, av_rescale_q(lastKey, AV_TIME_BASE_Q, _v.tb), AVSEEK_FLAG_BACKWARD);
    while (bytes < 256 << 20 && (rc = av_read_frame(_fmt, pk)) >= 0) {
        int64_t t = pktTime(pk);
        bytes += pk->size;
        if (t != AV_NOPTS_VALUE && (pk->stream_index == _v.st || pk->stream_index == _a.st))
            end = MAX(end, av_rescale_q(t, _fmt->streams[pk->stream_index]->time_base, AV_TIME_BASE_Q));
        if (t != AV_NOPTS_VALUE && pk->stream_index == _v.st) {
            int64_t us = av_rescale_q(t, _v.tb, AV_TIME_BASE_Q);
            if ([self isRandomAccess:pk]) {
                if (mkv && us > lastKey + 1000) { n = 0; break; }   // Cues are incomplete: the video goes on
                av_packet_free(&_lastKey);
                _lastKey = av_packet_clone(pk);
            }
            if (_lastKey) { n++; vEnd = MAX(vEnd, av_rescale_q(t + MAX(1, pk->duration), _v.tb, AV_TIME_BASE_Q)); }
        } else if (t != AV_NOPTS_VALUE && pk->stream_index == _a.st && n == 1 && av_rescale_q(t, _a.tb, AV_TIME_BASE_Q) > vEnd + kTrackGapUs) break;
        av_packet_unref(pk);
    }
    av_packet_free(&pk);
    if (!n) av_packet_free(&_lastKey);
    _videoEnd = vEnd;
    return rc == AVERROR_EOF && !(_fmt->pb && _fmt->pb->error) ? end : INT64_MAX;
}

// Segment boundaries: group the container's keyframe index (Matroska Cues)
// into ~6 s segments.  Without an index, use a fixed grid; each segment then
// starts at the first keyframe at/after its grid time (same rule on both
// sides of every boundary, so segments always tile exactly).  The grid also covers what lies
// after the index, when it stops well before the end (video shorter than the audio, or
// incomplete Cues): it would otherwise all be one segment, read into memory at once.
- (void)buildSegments {
    int64_t start = [self readsItself] || _fmt->start_time == AV_NOPTS_VALUE ? 0 : _fmt->start_time;
    int64_t end = start + ([self readsItself] ? av_rescale([self ownSamples], AV_TIME_BASE, [self ownRate]) : _fmt->duration);
    _end = end;
    int64_t target = (int64_t)(kTargetSegmentSeconds * AV_TIME_BASE);
    NSMutableArray<NSNumber *> *b = [NSMutableArray array];

    if (_idxSt >= 0 && ![self readsItself]) {
        AVStream *st = _fmt->streams[_idxSt];
        // Matroska loads Cues lazily, on the first seek.  Seek to the start: without Cues, a seek
        // further in reads all the way there and leaves an index of just that part.
        BOOL mkv = !strncmp(_fmt->iformat->name, "matroska", 8);
        av_seek_frame(_fmt, _idxSt, av_rescale_q(mkv ? start : start + _fmt->duration / 2, AV_TIME_BASE_Q, st->time_base), AVSEEK_FLAG_BACKWARD);
        int n = avformat_index_get_entries_count(st);
        int64_t *kf = malloc(sizeof(int64_t) * (n + 1)); int nk = 0;
        for (int i = 0; i < n; i++) {
            const AVIndexEntry *e = avformat_index_get_entry(st, i);
            if (e->flags & AVINDEX_KEYFRAME) kf[nk++] = av_rescale_q(e->timestamp, st->time_base, AV_TIME_BASE_Q);
        }
        qsort(kf, nk, sizeof(int64_t), cmp_i64);
        int64_t avEnd = nk && end - kf[nk - 1] > kMaxTailUs ? [self findVideoEnd:kf[nk - 1]] : INT64_MAX;
        if (nk > 1 && (double)(end - start) / nk < 30.0 * AV_TIME_BASE) {   // a usable index
            int64_t last = INT64_MIN;
            for (int i = 0; i < nk; i++) {
                if (kf[i] >= end) break;
                if (last == INT64_MIN || kf[i] - last >= target) { [b addObject:@(kf[i])]; last = kf[i]; }
            }
            // Every indexed keyframe is less than `target` after `last`, so the grid starts past them.
            if (last != INT64_MIN && end - last > kMaxTailUs) {
                int64_t dataEnd = MIN(avEnd, [self dataEnd:end]);
                for (int64_t t = last + target; t < dataEnd; t += target) [b addObject:@(t)];
            }
        }
        free(kf);
    }
    if (b.count == 0) {
        int64_t dataEnd = [self readsItself] ? end : [self dataEnd:end];
        for (int64_t t = start; t < dataEnd || t == start; t += target) [b addObject:@(t)];
    }
    // Avoid a tiny trailing segment.
    if (b.count > 1 && end - b.lastObject.longLongValue < target / 3) [b removeLastObject];

    _nseg = b.count;
    _starts = malloc(sizeof(int64_t) * (_nseg + 1));
    for (NSUInteger i = 0; i < _nseg; i++) _starts[i] = b[i].longLongValue;
    _starts[_nseg] = INT64_MAX;
}

// The index of an MP4 or MPEG-TS has decode times, which are before the first picture in any file
// with B-frames (before 0 in an MP4); only the display times tell where the file itself starts.
- (void)findOrigin {
    _origin = _starts[0];
    if (_origin >= 0 && _fmt->start_time != AV_NOPTS_VALUE && ![self readsItself]) _origin = MAX(_origin, _fmt->start_time);
    if (_origin >= 0 || _v.st < 0) return;
    int64_t t = [self firstTimeOfStream:_v.st];
    int64_t us = t != AV_NOPTS_VALUE ? av_rescale_q(t, _v.tb, AV_TIME_BASE_Q) : INT64_MAX;
    if (us < _starts[1] && us < _end) _origin = us;
}

- (double)lengthOf:(NSUInteger)i {
    int64_t s0 = i == 0 ? _origin : _starts[i];
    int64_t s1 = i + 1 < _nseg ? _starts[i + 1] : _end;
    return (s1 - s0) / (double)AV_TIME_BASE;
}
- (double)longestSegment {
    double r = 0;
    for (NSUInteger i = 0; i < _nseg; i++) r = MAX(r, [self lengthOf:i]);
    return r;
}
- (NSString *)entriesFrom:(NSUInteger)first {
    NSMutableString *m = [NSMutableString string];
    for (NSUInteger i = 0; i < _nseg; i++)
        [m appendFormat:@"#EXTINF:%.6f,\nseg%lu.m4s\n", [self lengthOf:i], (unsigned long)(first + i)];
    return m;
}
// Where the format changes, a discontinuity with an init segment of its own. AVPlayer plays on without a gap if only the
// sample rate changes (measured).
- (void)writePlaylist {
    NSMutableString *m = [[self entriesFrom:0] mutableCopy];
    double maxDur = [self longestSegment];
    NSUInteger n = _nseg, i = 0;
    for (Segmenter *s in _later) {
        [m appendFormat:@"#EXT-X-DISCONTINUITY\n#EXT-X-MAP:URI=\"init%lu.mp4\"\n%@", (unsigned long)++i, [s entriesFrom:n]];
        maxDur = MAX(maxDur, [s longestSegment]);
        n += s->_nseg;
    }
    _playlist = [NSString stringWithFormat:
                 @"#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:%d\n#EXT-X-MEDIA-SEQUENCE:0\n"
                  "#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-INDEPENDENT-SEGMENTS\n#EXT-X-MAP:URI=\"init.mp4\"\n%@#EXT-X-ENDLIST\n",
                 (int)ceil(maxDur), m];
}

// Earliest timestamp of one stream (min over its first packets, to allow for
// B-frame reordering), reading that stream alone.
- (int64_t)firstTimeOfStream:(int)si {
    for (unsigned i = 0; i < _fmt->nb_streams; i++) _fmt->streams[i]->discard = (int)i == si ? AVDISCARD_DEFAULT : AVDISCARD_ALL;
    // In an MP4, FFmpeg's seek to INT64_MIN can end up anywhere, even near the end of the file.
    const AVIndexEntry *e = !strncmp(_fmt->iformat->name, "mov", 3) ? avformat_index_get_entry(_fmt->streams[si], 0) : NULL;
    if (!e || av_seek_frame(_fmt, si, e->timestamp, AVSEEK_FLAG_BACKWARD) < 0)
        avformat_seek_file(_fmt, -1, INT64_MIN, INT64_MIN, INT64_MIN, 0);
    int64_t first = AV_NOPTS_VALUE;
    AVPacket *pk = av_packet_alloc();
    for (int n = 0; n < 32 && av_read_frame(_fmt, pk) >= 0; ) {
        if (pk->stream_index == si) {
            int64_t t = pktTime(pk);
            if (t != AV_NOPTS_VALUE && (first == AV_NOPTS_VALUE || t < first)) first = t;
            n++;
        }
        av_packet_unref(pk);
    }
    av_packet_free(&pk);
    for (unsigned i = 0; i < _fmt->nb_streams; i++) _fmt->streams[i]->discard = AVDISCARD_DEFAULT;
    return first;
}

// One silent frame in the format of passed-through audio (AC-3, E-AC-3, AAC), to fill in where
// there is none; and the time of the first real one.
- (void)prepareSilence {
    _firstAudioUs = AV_NOPTS_VALUE;
    if (_a.st < 0 || _transcode) return;
    AVCodecParameters *p = _fmt->streams[_a.st]->codecpar;
    const AVCodec *ec = avcodec_find_encoder(p->codec_id);
    AVCodecContext *e = ec ? avcodec_alloc_context3(ec) : NULL;
    if (!e) return;
    e->sample_rate = p->sample_rate;
    e->sample_fmt = AV_SAMPLE_FMT_FLTP;
    e->bit_rate = 192000;
    if (p->codec_id == AV_CODEC_ID_AAC) {
        // The decoder is set up for the source's channels and rate.  HE-AAC is AAC-LC at half the
        // rate (v2: and mono) plus extensions, which a frame may lack.
        int ch = p->profile == AV_PROFILE_AAC_HE_V2 ? 1 : p->ch_layout.nb_channels;
        if (ch < 1 || ch > 6) { avcodec_free_context(&e); return; }
        av_channel_layout_default(&e->ch_layout, ch);
        if (p->frame_size == 2048) e->sample_rate /= 2;
        e->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
    } else if (p->ch_layout.nb_channels == 1 || p->ch_layout.nb_channels == 2) av_channel_layout_default(&e->ch_layout, p->ch_layout.nb_channels);
    else e->ch_layout = (AVChannelLayout)AV_CHANNEL_LAYOUT_5POINT1;
    e->time_base = (AVRational){1, e->sample_rate};
    if (avcodec_open2(e, ec, NULL) >= 0) {
        AVFrame *fr = av_frame_alloc();
        AVPacket *out = av_packet_alloc();
        for (int i = 0; i < 4; i++) {
            fr->nb_samples = e->frame_size; fr->format = e->sample_fmt; fr->sample_rate = e->sample_rate;
            av_channel_layout_copy(&fr->ch_layout, &e->ch_layout);
            av_frame_get_buffer(fr, 0);
            for (int c = 0; c < fr->ch_layout.nb_channels; c++) memset(fr->extended_data[c], 0, fr->nb_samples * 4);
            fr->pts = (int64_t)i * e->frame_size;
            avcodec_send_frame(e, fr);
            av_frame_unref(fr);
            while (avcodec_receive_packet(e, out) >= 0) {
                if (_silence) av_packet_free(&_silence);
                _silence = av_packet_clone(out);
                av_packet_unref(out);
            }
        }
        av_packet_free(&out); av_frame_free(&fr);
        _silenceUs = av_rescale(e->frame_size, AV_TIME_BASE, e->sample_rate);
    }
    avcodec_free_context(&e);
    if (!_silence) return;
    // First audio and first video timestamps.  Each stream is read on its own:
    // files that aren't interleaved by time (many MP4s store long runs of one
    // track) would otherwise report a far-too-late first audio packet.
    int64_t firstA = [self firstTimeOfStream:_a.st];
    if (firstA == AV_NOPTS_VALUE) return;
    _firstAudioUs = av_rescale_q(firstA, _a.tb, AV_TIME_BASE_Q);
    if (_firstAudioUs - _origin >= 50000)
        _audioSummary = [_audioSummary stringByAppendingFormat:@" (silence added before audio starts at %.2f s)", _firstAudioUs / 1e6];
}

- (NSArray<Segmenter *> *)stretches { return [@[self] arrayByAddingObjectsFromArray:_later ?: @[]]; }
- (NSUInteger)segmentCount { NSUInteger n = _nseg; for (Segmenter *s in _later) n += s->_nseg; return n; }
- (NSString *)audioBrief {
    NSMutableOrderedSet *all = [NSMutableOrderedSet orderedSetWithObject:_audioBrief];
    for (Segmenter *s in _later) [all addObject:s->_audioBrief];
    return [all.array componentsJoinedByString:@", then "];
}
- (NSString *)audioBriefAt:(double)t {
    NSString *r = _audioBrief;
    for (Segmenter *s in _later) if (t >= s->_from - 0.001) r = s->_audioBrief;
    return r;
}
- (NSString *)audioSummary {
    NSMutableOrderedSet *all = [NSMutableOrderedSet orderedSetWithObject:_audioSummary];
    for (Segmenter *s in _later) [all addObject:s->_audioSummary];
    return [all.array componentsJoinedByString:@", then "];
}
- (BOOL)drpRendering { return _drp; }
- (BOOL)sendsPCM714 { for (Segmenter *s in _later) if (s->_dec.is714) return YES; return _dec.is714; }
- (double)preferredForwardBuffer { return _drp ? 15 : 0; }
- (NSString *)playlist { return _playlist; }
- (NSData *)initializationSegment:(NSUInteger)i { return i ? i <= _later.count ? _later[i - 1]->_init : nil : _init; }

// Matroska only: YES when a time is at or past the video track's last indexed keyframe.  With a
// still picture as video, or a video that ends long before the audio, FFmpeg's seek on the
// video track then reports success but can land near the end of the file, skipping the
// audio in between; with a single keyframe that happens at any time.  (Films don't get
// here: their segments start at indexed keyframes.)
- (BOOL)isPastVideoIndex:(int64_t)us {
    if (_idxSt < 0 || strncmp(_fmt->iformat->name, "matroska", 8)) return NO;
    AVStream *st = _fmt->streams[_idxSt];
    int n = avformat_index_get_entries_count(st);
    return n == 1 || (n > 0 && us >= av_rescale_q(avformat_index_get_entry(st, n - 1)->timestamp, st->time_base, AV_TIME_BASE_Q));
}

// YES when the index has a video keyframe at or after a time (so the video has not ended there).
- (BOOL)videoIsIndexedAfter:(int64_t)us {
    if (_v.st < 0 || us == INT64_MAX) return NO;
    AVStream *st = _fmt->streams[_v.st];
    int n = avformat_index_get_entries_count(st);
    return n > 0 && av_rescale_q(avformat_index_get_entry(st, n - 1)->timestamp, st->time_base, AV_TIME_BASE_Q) >= us;
}

// Read the packets belonging to segment k.  Video: from the first keyframe
// with pts >= start(k) up to (excluding) the first keyframe with
// pts >= start(k+1).  Audio: packets with pts in [start(k), start(k+1)).
// *vNext / *aNext receive the pts of the first packet of the next segment
// (AV_NOPTS_VALUE at end of file), used for the last sample's duration.
- (void)collect:(NSUInteger)k video:(PktList *)vl audio:(PktList *)al vNext:(int64_t *)vNext aNext:(int64_t *)aNext {
    [self collect:k video:vl audio:al vNext:vNext aNext:aNext eof:NULL];
}

- (void)collect:(NSUInteger)k video:(PktList *)vl audio:(PktList *)al vNext:(int64_t *)vNext aNext:(int64_t *)aNext eof:(BOOL *)eof {
    if ([self readsItself]) { if (eof) *eof = NO; *vNext = *aNext = AV_NOPTS_VALUE; return; }
    int64_t s0 = _starts[k], s1 = _starts[k + 1];
    AudioWindow aw = { .from = s0, .to = s1, .keepUntimed = _transcode, .done = _a.st < 0, .next = AV_NOPTS_VALUE };
    if (_transcode) {
        aw.from -= kDecodePrerollUs;
        if (s1 != INT64_MAX) aw.to += kDecodeMarginUs;
    }
    // FFmpeg reports a failed read (e.g. trouble on a network share) much like the end of the
    // file, or skips past it, but keeps the error in pb->error.  Read the segment again once;
    // if that fails too, keep the try that got more.
    const AudioWindow aw0 = aw;
    PktList v = {0}, a = {0};
    for (int try = 0; try < 2; try++) {
        PktList v2 = {0}, a2 = {0}; AudioWindow w2 = aw0; int64_t next2; BOOL eof2;
        if (try) usleep(250000);
        if (_fmt->pb) _fmt->pb->error = 0;   // FFmpeg never clears it
        [self readFrom:s0 to:s1 video:&v2 audio:&a2 window:&w2 vNext:&next2 eof:&eof2];
        _readFailed = _fmt->pb && _fmt->pb->error < 0;
        if (_readFailed) NSLog(@"PlayAtmos: read error in segment %lu (%s)%s", (unsigned long)k, av_err2str(_fmt->pb->error),
                               try ? "; playing what could be read" : ", trying again");
        if (!try || !_readFailed || v2.n + a2.n > v.n + a.n) {
            pl_free(&v); pl_free(&a);
            v = v2; a = a2; aw = w2; *vNext = next2;
            if (eof) *eof = eof2;
        } else { pl_free(&v2); pl_free(&a2); }
        if (!_readFailed) break;
    }
    for (int i = 0; i < v.n; i++) pl_push(vl, v.p[i]);
    for (int i = 0; i < a.n; i++) pl_push(al, a.p[i]);
    free(v.p); free(a.p);
    *aNext = aw.next;
    _audioTo = INT64_MIN;
    if (_readFailed) return;
    if (_lastKey) [self holdPicture:k video:vl vNext:vNext];
    // The sound must last as long as the segment; in the last one, as long as the picture.
    _audioTo = s1 != INT64_MAX ? s1 : INT64_MIN;
    if (s1 == INT64_MAX) for (int i = 0; i < vl->n; i++)
        _audioTo = MAX(_audioTo, av_rescale_q(pktTime(vl->p[i]) + vl->p[i]->duration, _v.tb, AV_TIME_BASE_Q));
    if (s1 == INT64_MAX) _audioTo = MIN(_audioTo, _end);   // a damaged timestamp can be hours ahead
    [self fillAudio:al from:k ? s0 : MAX(s0, _origin) to:_audioTo next:aNext];
}

// One pass over the file for `collect`: seek to before s0, then read until both tracks have passed s1.
- (void)readFrom:(int64_t)s0 to:(int64_t)s1 video:(PktList *)vl audio:(PktList *)al window:(AudioWindow *)aw
           vNext:(int64_t *)vNext eof:(BOOL *)eof {
    *eof = NO;
    *vNext = AV_NOPTS_VALUE;
    int seekSt = _idxSt >= 0 ? _idxSt : _a.st;
    if (_a.st >= 0 && [self isPastVideoIndex:s0 - kSeekMarginUs]) seekSt = _a.st;
    seekBefore(_fmt, _path, seekSt, _a.st, av_rescale_q(s0 - kSeekMarginUs, AV_TIME_BASE_Q, _fmt->streams[seekSt]->time_base));

    int vState = _v.st >= 0 ? 0 : 2;   // 0 waiting for keyframe, 1 collecting, 2 done
    int vExtra = 0;
    int64_t lastVideo = s0, lastAudio = s0;
    const BOOL videoAfterS0 = [self videoIsIndexedAfter:s0], videoAfterS1 = [self videoIsIndexedAfter:s1];
    BOOL tagNext = NO;   // the next pushed video packet starts the following segment
    AVPacket *pk = av_packet_alloc();
    for (;;) {
        if (vState == 2 && aw->done) break;
        if (av_read_frame(_fmt, pk) < 0) { *eof = YES; break; }
        int64_t t = pktTime(pk);
        // A track that has ended must not make every segment read the rest of the file.  Only the
        // segment with the end of the video reads on (FFmpeg writes a video's last frames after
        // all the audio when the audio is longer), unless it is a still picture.
        if (t != AV_NOPTS_VALUE && s1 != INT64_MAX) {
            if (pk->stream_index == _a.st) {
                int64_t us = av_rescale_q(t, _a.tb, AV_TIME_BASE_Q);
                lastAudio = us;
                BOOL ended = vState == 0 ? !videoAfterS0 : vl->n == 1 && !videoAfterS1;
                if (vState != 2 && aw->done && ended && us > MAX(s1, lastVideo) + kTrackGapUs) vState = 2;
            } else if (pk->stream_index == _v.st && vState == 2 && !aw->done) {
                int64_t us = av_rescale_q(t, _v.tb, AV_TIME_BASE_Q);
                if (us > MAX(s1, lastAudio) + kTrackGapUs) { *eof = YES; av_packet_unref(pk); break; }
            }
        }
        if (pk->stream_index == _a.st) takeAudio(aw, pk, _a.tb, al);
        else if (pk->stream_index == _v.st && vState != 2 && t != AV_NOPTS_VALUE) {
            int64_t us = av_rescale_q(t, _v.tb, AV_TIME_BASE_Q);
            BOOL key = [self isRandomAccess:pk];
            lastVideo = us;
            if (vState == 0 && key && us >= s0) {
                // Keyframes further apart than the grid: this one belongs to a later segment, and
                // this segment has no video (the init segment needs some, from wherever).
                if (us >= s1 && !_initializing) { *vNext = t; vState = 2; }
                else vState = 1;
            }
            if (vState == 1 && key && us >= s1 && vl->n > 0 && *vNext == AV_NOPTS_VALUE) {
                *vNext = t;
                tagNext = YES;
                if (_vtranscode) vExtra = 16; else vState = 2;
            }
            if (vState == 1) {
                AVPacket *q = av_packet_clone(pk);
                if (vl->n == 0) q->opaque = kSegStart;
                else if (tagNext) q->opaque = kSegEnd;   // tag exactly the boundary packet (flags may be missing)
                tagNext = NO;
                pl_push(vl, q);
                if (*vNext != AV_NOPTS_VALUE && --vExtra <= 0) vState = 2;
            }
        }
        av_packet_unref(pk);
    }
    av_packet_free(&pk);
}

// After the video's end (see findVideoEnd): its last frame lasts until the end of its segment, and
// later segments get the last keyframe.
- (void)holdPicture:(NSUInteger)k video:(PktList *)vl vNext:(int64_t *)vNext {
    int64_t s1 = k + 1 < _nseg ? _starts[k + 1] : MAX(_starts[k], _videoEnd) + (int64_t)(kTargetSegmentSeconds * AV_TIME_BASE);
    if (*vNext != AV_NOPTS_VALUE || (vl->n && k + 1 == _nseg)) return;   // video goes on, or the file ends here
    int64_t from = MAX(_starts[k], _videoEnd);
    if (!vl->n) {
        if (from >= s1) return;   // the previous segments' last frames reach past this one
        AVPacket *q = av_packet_clone(_lastKey);
        q->pts = q->dts = av_rescale_q(from, AV_TIME_BASE_Q, _v.tb);
        q->duration = av_rescale_q(s1 - from, AV_TIME_BASE_Q, _v.tb);
        q->flags |= AV_PKT_FLAG_KEY; q->opaque = kSegStart;
        pl_push(vl, q);
    }
    *vNext = av_rescale_q(MAX(s1, _videoEnd), AV_TIME_BASE_Q, _v.tb);
}

// AVPlayer needs sound for the whole film: it skips an opening without any, and stops where the
// sound ends.  So put silent frames wherever passed-through audio is missing in [s0, s1): before its
// start, in gaps, after its end.  A short remainder (under a frame) goes to the last silent frame,
// whose `duration` is set for that (see timingFor).  Between real frames only being off by
// kGapUs counts, since timestamps can wander; time is counted in frames, so that single lost
// ones add up.
- (void)fillAudio:(PktList *)al from:(int64_t)s0 to:(int64_t)s1 next:(int64_t *)next {
    if (!_silence || s1 <= s0) return;
    const int64_t edge = _silenceUs * 3 / 2;
    const AVRational ftb = {1, _fmt->streams[_a.st]->codecpar->sample_rate};
    PktList l = {0};
    int64_t from = s0, n = 0, at = s0;   // audio is complete up to `at`: n samples after `from`
    BOOL added = NO, real = NO;
    for (int i = 0; i <= al->n; i++) {
        AVPacket *p = i < al->n ? al->p[i] : NULL;
        int64_t t = p ? av_rescale_q(pktTime(p), _a.tb, AV_TIME_BASE_Q) : s1;
        BOOL gap;
        if (p) gap = t - at >= (real || s0 > _origin ? kGapUs : edge);
        else if (*next != AV_NOPTS_VALUE) gap = t - at >= edge && av_rescale_q(*next, _a.tb, AV_TIME_BASE_Q) - at >= kGapUs;
        else gap = t - at >= edge;
        if (gap && t - at <= kMaxFillUs) {
            added = YES;
            for (int64_t c = (t - at) / _silenceUs, j = 0; j < c; j++) {
                AVPacket *q = av_packet_clone(_silence);
                q->pts = q->dts = av_rescale_q(at + j * _silenceUs, AV_TIME_BASE_Q, _a.tb);
                q->duration = j == c - 1 ? MAX(1, av_rescale_q(t, AV_TIME_BASE_Q, _a.tb) - q->pts) : 0;
                q->stream_index = _a.st; q->opaque = kSynthetic;
                pl_push(&l, q);
            }
            if (!p) *next = av_rescale_q(s1, AV_TIME_BASE_Q, _a.tb);
        }
        if (!p) break;
        if (gap || !real) { from = t; n = 0; }
        real = YES;
        pl_push(&l, p);
        if (_a.frameSize > 0) at = from + av_rescale_q(n += _a.frameSize, ftb, AV_TIME_BASE_Q);
        else at = MAX(at, t + MAX(_silenceUs, av_rescale_q(p->duration, _a.tb, AV_TIME_BASE_Q)));
    }
    if (added) { free(al->p); *al = l; } else free(l.p);
}

- (BOOL)isAlbum { return _folderAlbum || _sacd; }
- (NSString *)mediaPath { return _path; }

- (void)describeTranscode {
    AVCodecParameters *p = _fmt->streams[_a.st]->codecpar;
    const char *prof = avcodec_profile_name(p->codec_id, p->profile);
    if (_drp) {
        _audioSummary = [NSString stringWithFormat:@"%s%s%s %d ch bed → 7.1.4 PCM (Atmos objects rendered by the Dolby Reference Player, "
                                                    "decoding from the start; after a jump ahead the 7.1 bed plays until it catches up)",
                         avcodec_get_name(p->codec_id), prof ? " " : "", prof ? prof : "", p->ch_layout.nb_channels];
        return;
    }
    if (_sacd) {
        _audioSummary = [NSString stringWithFormat:@"SACD, DSD64%@ %d ch → 88.2 kHz 24-bit ALAC %d ch", _sacd.compressed ? @" (DST)" : @"", p->ch_layout.nb_channels, _dec.layout->nb_channels];
        return;
    }
    if (_dsf.bitRate) {
        _audioSummary = [NSString stringWithFormat:@"DSD%d %d ch → %.4g kHz 24-bit %@ %d ch", dsdMultiple(_dsf.bitRate), p->ch_layout.nb_channels, _dec.rate / 1000.0,
                         _dec.isPCM ? @"PCM" : @"ALAC", _dec.layout->nb_channels];
        return;
    }
    if (_dec.is714) {
        BOOL labeled = p->ch_layout.order != AV_CHANNEL_ORDER_UNSPEC;
        _audioSummary = [NSString stringWithFormat:@"%s%s%s %@%@ → 24-bit PCM, all %d channels", avcodec_get_name(p->codec_id),
                         prof ? " " : "", prof ? prof : "", p->ch_layout.nb_channels == 10 ? @"5.1.4" : @"7.1.4",
                         labeled ? @"" : @" (no channel labels, film order assumed)", p->ch_layout.nb_channels];
        return;
    }
    if (_dec.isQuad) {
        _audioSummary = [NSString stringWithFormat:@"%s%s%s Quad → 24-bit PCM, back channels to the rear speakers", avcodec_get_name(p->codec_id), prof ? " " : "", prof ? prof : ""];
        return;
    }
    _audioSummary = [NSString stringWithFormat:@"%s%s%s %d ch → ALAC %d ch (lossless re-encode)", avcodec_get_name(p->codec_id),
                     prof ? " " : "", prof ? prof : "", p->ch_layout.nb_channels, _dec.layout->nb_channels];
    // Non-ASCII text must go through NSString, not %s (which assumes MacRoman).
    if (isAtmosTrueHD(p)) _audioSummary = [_audioSummary stringByAppendingString:@" — TrueHD Atmos objects NOT rendered, bed only"];
}

- (AVCodecContext *)newEncoder {
    // PCM (7.1.4, quad): the "encoder" only supplies codec parameters for the init segment
    // (24-bit PCM -> 'ipcm' with a 'chnl' layout); segments are written directly.
    const AVCodec *ec = avcodec_find_encoder(_dec.isPCM ? AV_CODEC_ID_PCM_S24LE : AV_CODEC_ID_ALAC);
    AVCodecContext *e = avcodec_alloc_context3(ec);
    e->sample_rate = _dec.rate;
    e->sample_fmt = _dec.isPCM ? AV_SAMPLE_FMT_S32 : AV_SAMPLE_FMT_S32P;
    e->bits_per_raw_sample = 24;
    av_channel_layout_copy(&e->ch_layout, _dec.layout);
    e->time_base = (AVRational){1, _dec.rate};
    if (avcodec_open2(e, ec, NULL) < 0) avcodec_free_context(&e);
    return e;
}

// Decode `raw` and keep exactly the samples [ceil(s0*sr), ceil(s1*sr)) of segment k,
// then encode them to ALAC.  Output packets get pts in samples (1/sr).
- (void)transcodeSegment:(NSUInteger)k raw:(PktList *)raw eof:(BOOL)eof out:(PktList *)out firstSample:(int64_t *)firstSample {
    const int64_t sr = _dec.rate;
    int64_t n0 = av_rescale_rnd(_starts[k], sr, AV_TIME_BASE, AV_ROUND_UP);
    int64_t n1 = k + 1 < _nseg ? av_rescale_rnd(_starts[k + 1], sr, AV_TIME_BASE, AV_ROUND_UP) : INT64_MAX;
    *firstSample = n0;
    _standIn = NO;
    // Silence where the source has no sound, as fillAudio does for passed-through audio.
    const int64_t padTo = [self readsItself] || _audioTo == INT64_MIN ? n0 : av_rescale_rnd(_audioTo, sr, AV_TIME_BASE, AV_ROUND_UP);
    if (_drp) {
        // Atmos from the continuous DRP decode when it has (or soon will have) these
        // frames; otherwise the lossless bed below, in the same 12-channel format.
        // The first request (init segment) may wait for DRP's one-time plugin scan.
        NSData *f = [_drpStream framesFrom:n0 to:n1 wait:_initializing ? 40 : 8];
        if (f) {
            int64_t have = (int64_t)f.length / kFrameBytes;
            if (padTo - n0 > have) { NSMutableData *m = [f mutableCopy]; m.length = (NSUInteger)((padTo - n0) * kFrameBytes); f = m; have = padTo - n0; }
            pushPCM24(out, f.bytes, have, n0, kFrameBytes);
            return;
        }
        _standIn = YES;
    }
    const int nch = _dec.layout->nb_channels;
    size_t have = 0;
    int32_t **pcm;
    if ([self readsItself]) {
        n1 = MIN(n1, [self ownSamples]);
        pcm = _sacd ? [_sacd pcmFrom:n0 to:n1 missing:&_standIn] : _dsd ? [_dsd pcmFrom:n0 to:n1 layout:_dec.layout missing:&_standIn]
            : [_folderAlbum pcmFrom:n0 to:n1 like:_dec missing:&_standIn];
        have = pcm ? (size_t)(n1 - n0) : 0;
    } else pcm = [_dec decode:raw eof:eof from:n0 to:n1 count:&have];
    if (!pcm) return;
    if (padTo - n0 > (int64_t)have) {
        size_t all = (size_t)(padTo - n0);
        for (int c = 0; c < nch; c++) { pcm[c] = realloc(pcm[c], all * 4); memset(pcm[c] + have, 0, (all - have) * 4); }
        have = all;
    }

    if (_dec.isPCM) {   // interleave as 24-bit (with DRP this is the bed stand-in, heights silent)
        const int bytes = 3 * nch;
        NSMutableData *fb = [NSMutableData dataWithLength:have * (size_t)bytes];
        uint8_t *d = fb.mutableBytes;
        for (size_t j = 0; j < have; j++)
            for (int c = 0; c < nch; c++) {
                uint32_t v = (uint32_t)pcm[c][j];
                *d++ = (uint8_t)(v >> 8); *d++ = (uint8_t)(v >> 16); *d++ = (uint8_t)(v >> 24);
            }
        pushPCM24(out, fb.bytes, (int64_t)have, n0, bytes);
        freePCM(pcm, nch);
        return;
    }
    AVFrame *fr = av_frame_alloc();
    AVCodecContext *enc = [self newEncoder];
    AVPacket *pk = av_packet_alloc();
    for (size_t off = 0; enc && off <= have; ) {
        if (off < have) {
            int n = (int)MIN((size_t)enc->frame_size, have - off);
            fr->nb_samples = n; fr->format = AV_SAMPLE_FMT_S32P; fr->sample_rate = (int)sr;
            av_channel_layout_copy(&fr->ch_layout, _dec.layout);
            av_frame_get_buffer(fr, 0);
            for (int c = 0; c < nch; c++) memcpy(fr->extended_data[c], pcm[c] + off, n * 4);
            fr->pts = (int64_t)off;
            avcodec_send_frame(enc, fr);
            av_frame_unref(fr);
            off += n;
        } else { avcodec_send_frame(enc, NULL); off++; }
        while (avcodec_receive_packet(enc, pk) >= 0) {
            AVPacket *q = av_packet_clone(pk);
            q->pts = q->dts = n0 + pk->pts;
            pl_push(out, q);
            av_packet_unref(pk);
        }
    }
    av_packet_free(&pk);
    av_frame_free(&fr);
    if (enc) avcodec_free_context(&enc);
    freePCM(pcm, nch);
}

// 24-bit frames of `bytes` each -> PCM packets starting at sample n0,
// pts in samples (1/sr) as in the ALAC path.
static const int kPcmPacketSamples = 1024;
static void pushPCM24(PktList *out, const uint8_t *frames, int64_t n, int64_t n0, int bytes) {
    for (int64_t q = 0; q < n; q += kPcmPacketSamples) {
        int m = (int)MIN((int64_t)kPcmPacketSamples, n - q);
        AVPacket *pk = av_packet_alloc();
        if (av_new_packet(pk, m * bytes) < 0) { av_packet_free(&pk); return; }
        memcpy(pk->data, frames + q * bytes, (size_t)(m * bytes));
        pk->pts = pk->dts = n0 + q;
        pk->duration = m;
        pk->flags |= AV_PKT_FLAG_KEY;
        pl_push(out, pk);
    }
}

// --- Video conversion fallback -------------------------------------------------
// Container keyframe flags can't be trusted for these codecs (e.g. VC-1 Blu-ray
// remuxes flag every frame).  A converted segment is decoded from scratch, so it
// must start where decoding can really start:
//   VC-1      entry-point (0x0E) or sequence (0x0F) header
//   MPEG-1/2  sequence (0xB3) or GOP (0xB8) header
//   MPEG-4 Pt2 first VOP (0xB6) is an I-VOP (vop_coding_type == 0)
static BOOL bitstreamRandomAccess(enum AVCodecID c, const uint8_t *d, int n) {
    int lim = MIN(n - 4, 1024);
    for (int i = 0; i < lim; i++) {
        if (d[i] || d[i + 1] || d[i + 2] != 1) continue;
        uint8_t code = d[i + 3];
        switch (c) {
            case AV_CODEC_ID_VC1:
                if (code == 0x0E || code == 0x0F) return YES;
                if (code == 0x0D) return NO;               // frame start without entry point
                break;
            case AV_CODEC_ID_MPEG1VIDEO: case AV_CODEC_ID_MPEG2VIDEO:
                if (code == 0xB3 || code == 0xB8) return YES;
                if (code == 0x00) return NO;               // picture start
                break;
            case AV_CODEC_ID_MPEG4:
                if (code == 0xB6) return i + 4 < n && (d[i + 4] >> 6) == 0;
                break;
            default: return YES;
        }
    }
    return NO;
}

- (BOOL)isRandomAccess:(const AVPacket *)pk {
    // When the bitstream carries entry markers, it alone decides: container flags
    // are unreliable both ways (all frames flagged, or flags lost after a seek).
    if (_raCheck) return bitstreamRandomAccess(_fmt->streams[_v.st]->codecpar->codec_id, pk->data, pk->size);
    return (pk->flags & AV_PKT_FLAG_KEY) != 0;
}

// VideoToolbox (via libavcodec) emits Annex-B (start codes); MP4 samples need
// 4-byte length prefixes.  SPS/PPS/AUD are dropped: they live in avcC.
// Our own H.264 (`own`) loses its parameter sets, which the init segment has.  In a source they can
// change midway, so there they stay.
static AVPacket *annexBToAVCC(const AVPacket *in, BOOL own) {
    const uint8_t *b = in->data; int n = in->size;
    NSMutableData *o = [NSMutableData data];
    int i = 0;
    while (i + 3 <= n) {
        int sc = (b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1) ? 3 : (i + 4 <= n && !b[i] && !b[i + 1] && !b[i + 2] && b[i + 3] == 1) ? 4 : 0;
        if (!sc) { i++; continue; }
        int start = i + sc, j = start;
        while (j + 3 <= n && !(b[j] == 0 && b[j + 1] == 0 && (b[j + 2] == 1 || (j + 3 < n && b[j + 2] == 0 && b[j + 3] == 1)))) j++;
        if (j + 3 > n) j = n;
        int len = j - start;
        while (len > 0 && b[start + len - 1] == 0) len--;   // trailing zero bytes before next start code
        if (len > 0) {
            int type = b[start] & 0x1f;
            if (!own || (type != 7 && type != 8 && type != 9)) {
                uint32_t be = CFSwapInt32HostToBig((uint32_t)len);
                [o appendBytes:&be length:4];
                [o appendBytes:b + start length:len];
            }
        }
        i = j;
    }
    AVPacket *q = av_packet_alloc();
    av_new_packet(q, (int)o.length);
    memcpy(q->data, o.bytes, o.length);
    av_packet_copy_props(q, in);
    return q;
}

- (NSString *)setupVideoTranscode {
    AVStream *st = _fmt->streams[_v.st];
    const AVCodec *dc = avcodec_find_decoder(st->codecpar->codec_id);
    _vdec = avcodec_alloc_context3(dc);
    avcodec_parameters_to_context(_vdec, st->codecpar);
    _vdec->pkt_timebase = st->time_base;
    _vdec->thread_count = 0;   // auto
    _vdec->flags |= AV_CODEC_FLAG_COPY_OPAQUE;   // packet tags -> frames (segment boundaries)
    if (avcodec_open2(_vdec, dc, NULL) < 0) return @"Could not open the video decoder.";
    // ~0.25 bits per pixel per frame: about 12 Mb/s for 1080p24, 3 Mb/s for DVD.
    double fps = av_q2d(st->avg_frame_rate);
    if (!(fps > 1 && fps < 121)) fps = 25;
    _vbitrate = (int64_t)(st->codecpar->width * st->codecpar->height * fps * 0.25);
    _vbitrate = MAX(2000000, MIN(25000000, _vbitrate));
    enum AVCodecID cid = st->codecpar->codec_id;
    if (cid == AV_CODEC_ID_VC1 || cid == AV_CODEC_ID_MPEG1VIDEO || cid == AV_CODEC_ID_MPEG2VIDEO || cid == AV_CODEC_ID_MPEG4) {
        avformat_seek_file(_fmt, -1, INT64_MIN, INT64_MIN, INT64_MIN, 0);
        AVPacket *pk = av_packet_alloc();
        int seen = 0, ra = 0, flagged = 0, nopts = 0;
        while (seen < 200 && av_read_frame(_fmt, pk) >= 0) {
            if (pk->stream_index == _v.st) {
                seen++;
                nopts += pk->pts == AV_NOPTS_VALUE;
                flagged += (pk->flags & AV_PKT_FLAG_KEY) != 0;
                ra += bitstreamRandomAccess(cid, pk->data, pk->size);
            }
            av_packet_unref(pk);
        }
        av_packet_free(&pk);
        _raCheck = ra > 0;   // no markers at all: fall back to the container's flags
        AVRational fr = st->avg_frame_rate.num > 0 ? st->avg_frame_rate : st->r_frame_rate;
        _vCadence = seen > 0 && nopts * 2 > seen && fr.num > 0 && fr.den > 0;
        (void)flagged;
    }
    AVCodecContext *probe = [self newVideoEncoder];
    if (!probe) return @"The hardware H.264 encoder is not available.";
    avcodec_free_context(&probe);
    return nil;
}

- (AVCodecContext *)newVideoEncoder {
    const AVCodec *ec = avcodec_find_encoder_by_name("h264_videotoolbox");
    if (!ec) return NULL;
    AVStream *st = _fmt->streams[_v.st];
    AVCodecParameters *p = st->codecpar;
    AVCodecContext *e = avcodec_alloc_context3(ec);
    e->width = p->width & ~1; e->height = p->height & ~1;
    e->pix_fmt = AV_PIX_FMT_YUV420P;
    e->time_base = st->time_base;
    if (st->avg_frame_rate.num > 0) e->framerate = st->avg_frame_rate;
    e->sample_aspect_ratio = av_guess_sample_aspect_ratio(_fmt, st, NULL);
    e->bit_rate = _vbitrate;
    e->max_b_frames = 0;           // decode order == display order: simple timing
    e->gop_size = 100000;          // one keyframe per segment (the first frame)
    e->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
    e->color_primaries = p->color_primaries; e->color_trc = p->color_trc;
    e->colorspace = p->color_space; e->color_range = p->color_range;
    AVDictionary *o = NULL;
    av_dict_set(&o, "profile", "high", 0);
    if (avcodec_open2(e, ec, &o) < 0) avcodec_free_context(&e);
    av_dict_free(&o);
    return e;
}

// Decode the segment's packets and re-encode the frames whose display time lies in
// [first keyframe, next segment's keyframe) to H.264.  Output packets carry the
// source timestamps (stream time base).  `par` (optional) receives the encoder's
// parameters (avcC) for the init segment.
- (void)transcodeVideo:(PktList *)raw next:(int64_t)vNext out:(PktList *)out params:(AVCodecParameters *)par {
    if (raw->n == 0) return;
    AVCodecContext *enc = [self newVideoEncoder];
    if (!enc) return;
    avcodec_flush_buffers(_vdec);
    AVFrame *fr = av_frame_alloc(), *cv = av_frame_alloc();
    cv->format = enc->pix_fmt; cv->width = enc->width; cv->height = enc->height;
    av_frame_get_buffer(cv, 0);
    AVPacket *ep = av_packet_alloc();
    __block int64_t lastPts = INT64_MIN, endPts = AV_NOPTS_VALUE, base = AV_NOPTS_VALUE, nOut = 0, before = 0;
    __block BOOL first = YES, started = NO, ended = NO;
    AVStream *vst = _fmt->streams[_v.st];
    AVRational rate = vst->avg_frame_rate.num > 0 ? vst->avg_frame_rate : vst->r_frame_rate;
    AVRational frameDur = (AVRational){ rate.den, rate.num };   // seconds per frame
    BOOL cadence = _vCadence;
    const BOOL timed = !cadence && raw->p[0]->pts != AV_NOPTS_VALUE;   // the container has display times
    const int64_t firstKey = pktTime(raw->p[0]);
    void (^drainEncoder)(void) = ^{
        while (avcodec_receive_packet(enc, ep) >= 0) {
            AVPacket *q = annexBToAVCC(ep, YES);
            q->dts = q->pts;
            pl_push(out, q);
            av_packet_unref(ep);
        }
    };
    void (^emit)(AVFrame *) = ^(AVFrame *f) {
        int64_t t = f->best_effort_timestamp;
        // Frames come out in display order: keep those from this segment's keyframe up
        // to (not including) the next segment's keyframe.  Open-GOP frames that display
        // before a keyframe but decode after it therefore stay with the earlier segment.
        if (f->opaque == kSegStart) started = YES;
        // If a boundary keyframe can't be decoded its tag never comes out: go by the times then.
        // (Without display times: a few frames can come before the keyframe, but not many.)
        if (!started && t != AV_NOPTS_VALUE && (timed ? t > firstKey : ++before > 8)) started = YES;
        if (timed && started && !ended && vNext != AV_NOPTS_VALUE && t != AV_NOPTS_VALUE && t > vNext && f->opaque != kSegEnd) { ended = YES; endPts = vNext; }
        // Without container display times, libavcodec's timestamp guess can jump by
        // many frames; frames arrive in display order, so count them at the frame rate
        // from the segment's first frame (whose guessed time is reliable).
        if (cadence && started && !ended && t != AV_NOPTS_VALUE) {
            if (base == AV_NOPTS_VALUE) base = t;
            t = base + av_rescale_q(nOut, frameDur, vst->time_base);
        }
        if (f->opaque == kSegEnd) { ended = YES; endPts = t; }
        if (!started || ended || t == AV_NOPTS_VALUE || t <= lastPts) return;
        if (cadence) nOut++;
        lastPts = t;
        AVFrame *src = f;
        if (f->format != enc->pix_fmt || f->width != enc->width || f->height != enc->height) {
            _sws = sws_getCachedContext(_sws, f->width, f->height, f->format, enc->width, enc->height, enc->pix_fmt,
                                        SWS_BICUBIC, NULL, NULL, NULL);
            av_frame_make_writable(cv);
            sws_scale(_sws, (const uint8_t *const *)f->data, f->linesize, 0, f->height, cv->data, cv->linesize);
            src = cv;
        }
        src->pts = t;
        src->pict_type = first ? AV_PICTURE_TYPE_I : AV_PICTURE_TYPE_NONE;
        first = NO;
        avcodec_send_frame(enc, src);
        drainEncoder();
    };
    for (int i = 0; i <= raw->n; i++) {
        if (i < raw->n) { if (avcodec_send_packet(_vdec, raw->p[i]) < 0) continue; }
        else avcodec_send_packet(_vdec, NULL);
        while (avcodec_receive_frame(_vdec, fr) >= 0) { emit(fr); av_frame_unref(fr); }
    }
    avcodec_send_frame(enc, NULL);
    drainEncoder();
    // Durations from consecutive timestamps (last one runs to the next segment).
    for (int i = 0; i < out->n; i++) {
        int64_t nx = i + 1 < out->n ? out->p[i + 1]->pts : (endPts != AV_NOPTS_VALUE ? endPts : vNext);
        if (nx != AV_NOPTS_VALUE) out->p[i]->duration = nx - out->p[i]->pts;
    }
    if (par) avcodec_parameters_from_context(par, enc);
    av_packet_free(&ep);
    av_frame_free(&fr); av_frame_free(&cv);
    avcodec_free_context(&enc);
}

// Per-sample output timing for one track, in the output track timescale.
typedef struct { uint64_t baseDts; uint32_t *dur; int32_t *cto; } Timing;

- (Timing)timingFor:(Track *)tr packets:(PktList *)l next:(int64_t)next video:(BOOL)isVideo {
    Timing T = { 0, calloc(l->n, 4), calloc(l->n, 4) };
    if (l->n == 0) return T;
    AVRational ots = (AVRational){1, (int)tr->timescale};
    int64_t off = av_rescale_q(kPresentationOffsetUs, AV_TIME_BASE_Q, tr->tb);
    // MP4 decode times can't be negative: a file that starts before 0 (cut without re-encoding) is
    // moved to start there.
    const int64_t lead = _origin < 0 ? av_rescale_q(-_origin, AV_TIME_BASE_Q, ots) : 0;
#define R(x) av_rescale_q((x), tr->tb, ots)
    if (isVideo) {
        // Decode times = presentation times sorted ascending (tiles exactly across segments).
        int64_t *sorted = malloc(sizeof(int64_t) * (l->n + 1));
        for (int i = 0; i < l->n; i++) sorted[i] = pktTime(l->p[i]);
        qsort(sorted, l->n, sizeof(int64_t), cmp_i64);
        int64_t endT = next;
        // Converted video carries exact per-frame durations up to the next segment's
        // first displayed frame; prefer them over the container's (decode-time) value.
        if (_vtranscode && l->p[l->n - 1]->duration > 0) endT = sorted[l->n - 1] + l->p[l->n - 1]->duration;
        if (endT == AV_NOPTS_VALUE) {
            int64_t d = l->p[l->n - 1]->duration;
            if (d <= 0) d = l->n > 1 ? (sorted[l->n - 1] - sorted[0]) / (l->n - 1) : 1;
            endT = sorted[l->n - 1] + d;
        }
        sorted[l->n] = endT;
        T.baseDts = (uint64_t)MAX(0, R(sorted[0]) + lead);
        for (int i = 0; i < l->n; i++) {
            int64_t dts = R(sorted[i]);
            T.dur[i] = (uint32_t)MAX(1, R(sorted[i + 1]) - dts);
            int64_t c = R(pktTime(l->p[i]) + off) - dts;
            T.cto[i] = (int32_t)MAX(0, c);
        }
        free(sorted);
    } else if (_transcode) {
        AVRational str = (AVRational){1, _dec.rate};
        T.baseDts = (uint64_t)MAX(0, av_rescale_q(l->p[0]->pts, str, ots) + av_rescale_q(kPresentationOffsetUs, AV_TIME_BASE_Q, ots) + lead);
        for (int i = 0; i < l->n; i++) T.dur[i] = (uint32_t)MAX(1, av_rescale_q(l->p[i]->duration, str, ots));
    } else {
        T.baseDts = (uint64_t)MAX(0, R(pktTime(l->p[0]) + off) + lead);
        BOOL constFrames = tr->frameSize > 0 && (int)tr->timescale == _fmt->streams[tr->st]->codecpar->sample_rate;
        int64_t at = (int64_t)T.baseDts;   // where frame i starts when counting durations
        for (int i = 0; i < l->n; i++) {
            BOOL joint = l->p[i]->opaque == kSynthetic && l->p[i]->duration > 0;   // last silent frame before real ones
            int64_t t0 = pktTime(l->p[i]);
            int64_t t1 = i + 1 < l->n ? pktTime(l->p[i + 1]) : (next != AV_NOPTS_VALUE ? next : t0 + l->p[i]->duration);
            if (constFrames) { T.dur[i] = joint ? (uint32_t)MAX(1, R(t1 + off) + lead - at) : (uint32_t)tr->frameSize; at += T.dur[i]; continue; }
            T.dur[i] = (uint32_t)MAX(1, R(t1) - R(t0));
        }
    }
#undef R
    return T;
}

// AAC in MPEG-TS has an ADTS header on every frame, MP4 none.  Returns the first header's
// settings as MP4 wants them (AudioSpecificConfig), 0 if there was no header.
static int stripADTS(PktList *l) {
    int asc = 0;
    for (int i = 0; i < l->n; i++) {
        AVPacket *p = l->p[i];
        if (p->size < 9 || p->data[0] != 0xFF || (p->data[1] & 0xF6) != 0xF0) continue;
        if (!asc) asc = ((p->data[2] >> 6) + 1) << 11 | (p->data[2] >> 2 & 15) << 7 | ((p->data[2] & 1) << 2 | p->data[3] >> 6) << 3;
        int h = p->data[1] & 1 ? 7 : 9;
        p->data += h; p->size -= h;
    }
    return asc;
}

// --- Init segment: let libavformat's mp4 muxer build the moov (it writes
// correct avcC/hvcC and a dec3 box including the JOC extension), then keep
// only ftyp+moov and read back the track ids and timescales it chose.
static int memWrite(void *opaque, const uint8_t *buf, int size) {
    [(__bridge NSMutableData *)opaque appendBytes:buf length:size];
    return size;
}

- (BOOL)buildInit {
    _initializing = YES;
    BOOL ok = [self buildInitSegment];
    _initializing = NO;
    return ok;
}

- (BOOL)buildInitSegment {
    PktList vl = {0}, al = {0}; int64_t vn, an; BOOL eof;
    [self collect:0 video:&vl audio:&al vNext:&vn aNext:&an eof:&eof];
    _timeOrigin = _origin / 1e6;
    int64_t firstV = INT64_MAX;
    for (int i = 0; i < vl.n; i++) firstV = MIN(firstV, av_rescale_q(pktTime(vl.p[i]), _v.tb, AV_TIME_BASE_Q));
    if (_nseg == 1 ? vl.n > 0 : firstV < _starts[1]) _timeOrigin = firstV / 1e6;
    // The muxer must see audio packets to build dec3/esds.  If the audio starts
    // later than the first segment, take it from the first segment that has some.
    NSUInteger k0 = 1;
    while (_firstAudioUs != AV_NOPTS_VALUE && k0 + 1 < _nseg && _starts[k0 + 1] <= _firstAudioUs) k0++;
    for (NSUInteger k = k0; _a.st >= 0 && !_transcode && realCount(&al) == 0 && k < MIN(_nseg, k0 + 20); k++) {
        PktList v2 = {0};
        [self collect:k video:&v2 audio:&al vNext:&vn aNext:&an eof:&eof];
        pl_free(&v2);
    }
    AVCodecParameters *vpar = NULL;
    if (_vtranscode) {
        vpar = avcodec_parameters_alloc();
        PktList ev = {0};
        [self transcodeVideo:&vl next:vn out:&ev params:vpar];
        pl_free(&vl); vl = ev;
        if (vl.n == 0) { avcodec_parameters_free(&vpar); return NO; }
    }
    AVCodecContext *enc = NULL;
    if (_transcode) {
        PktList enc0 = {0}; int64_t first;
        [self transcodeSegment:0 raw:&al eof:eof out:&enc0 firstSample:&first];
        pl_free(&al); al = enc0;
        if (_drp && _drpStream.failed) {
            [_drpStream stop]; _drpStream = nil;
            // DRP is installed but did not decode (e.g. Rosetta missing): play the bed.
            pl_free(&vl); pl_free(&al);
            if (vpar) avcodec_parameters_free(&vpar);
            _drp = NO;
            NSString *msg;
            _dec = [AudioDecoder decoderForStream:_fmt->streams[_a.st] as714:NO rearQuad:_rearSpeakers message:&msg];
            if (!_dec) return NO;
            [self describeTranscode];
            _audioSummary = [_audioSummary stringByAppendingString:@" (Dolby Reference Player found but failed to decode)"];
            [self describeBrief];
            return [self buildInitSegment];
        }
        enc = [self newEncoder];
        if (!enc) return NO;
    }

    NSMutableData *out = [NSMutableData data];
    AVFormatContext *oc = NULL;
    avformat_alloc_output_context2(&oc, NULL, "mp4", NULL);
    if (!oc) return NO;
    uint8_t *iobuf = av_malloc(65536);
    oc->pb = avio_alloc_context(iobuf, 65536, 1, (__bridge void *)out, NULL, memWrite, NULL);
    Track *trs[2] = { &_v, &_a };
    int outIndex[2] = { -1, -1 }, nout = 0;
    for (int t = 0; t < 2; t++) {
        if (trs[t]->st < 0) continue;
        AVStream *in = _fmt->streams[trs[t]->st];
        AVStream *os = avformat_new_stream(oc, NULL);
        if (t == 1 && enc) { avcodec_parameters_from_context(os->codecpar, enc); os->time_base = enc->time_base; }
        else if (t == 0 && vpar) { avcodec_parameters_copy(os->codecpar, vpar); os->time_base = in->time_base; }
        else { avcodec_parameters_copy(os->codecpar, in->codecpar); os->time_base = in->time_base; }
        os->codecpar->codec_tag = 0;
        if (t == 1 && in->codecpar->codec_id == AV_CODEC_ID_AAC) {
            int asc = stripADTS(&al);
            if (asc && !os->codecpar->extradata_size) {
                os->codecpar->extradata = av_mallocz(2 + AV_INPUT_BUFFER_PADDING_SIZE);
                os->codecpar->extradata_size = 2;
                AV_WB16(os->codecpar->extradata, asc);
            }
        }
        if (in->codecpar->codec_id == AV_CODEC_ID_HEVC) {
            os->codecpar->codec_tag = MKTAG('h', 'v', 'c', '1');
            if (vl.n > 0) fillHEVCParameterSets(os->codecpar, vl.p[0]);
        }
        outIndex[t] = nout++;
    }
    AVDictionary *opt = NULL;
    av_dict_set(&opt, "movflags", "frag_custom+delay_moov+default_base_moof", 0);
    av_dict_set(&opt, "use_editlist", "0", 0);
    BOOL headerWritten = avformat_write_header(oc, &opt) >= 0, ok = headerWritten;
    av_dict_free(&opt);
    // Feed a few packets of each track so the muxer can parse codec headers.
    PktList *ls[2] = { &vl, &al };
    for (int t = 0; t < 2 && ok; t++) {
        if (outIndex[t] < 0) continue;
        int64_t prevDts = INT64_MIN;
        for (int i = 0, fed = 0; i < ls[t]->n && fed < 8; i++) {
            if (ls[t]->p[i]->opaque == kSynthetic) continue;   // codec headers from real frames only
            fed++;
            AVPacket *p = av_packet_clone(ls[t]->p[i]);
            p->stream_index = outIndex[t];
            int64_t tt = pktTime(p);
            p->pts = tt; p->dts = MAX(tt, prevDts == INT64_MIN ? tt : prevDts + 1); prevDts = p->dts;
            if (p->pts < p->dts) p->pts = p->dts;
            AVRational itb = (t == 1 && enc) ? enc->time_base : _fmt->streams[trs[t]->st]->time_base;
            av_packet_rescale_ts(p, itb, oc->streams[outIndex[t]]->time_base);
            if (av_write_frame(oc, p) < 0) ok = NO;
            av_packet_free(&p);
        }
    }
    if (ok) av_write_frame(oc, NULL);   // flush fragment -> moov is emitted
    if (headerWritten) av_write_trailer(oc);   // after a refused header FFmpeg crashes here
    avio_flush(oc->pb);
    av_freep(&oc->pb->buffer);
    avio_context_free(&oc->pb);
    avformat_free_context(oc);
    pl_free(&vl); pl_free(&al);
    if (enc) avcodec_free_context(&enc);
    if (vpar) avcodec_parameters_free(&vpar);
    if (!ok) return NO;

    const uint8_t *d = out.bytes; size_t len = out.length, mlen = 0, flen = 0;
    const uint8_t *ftyp = findBox(d, len, "ftyp", &flen);
    const uint8_t *moov = findBox(d, len, "moov", &mlen);
    if (!ftyp || !moov) return NO;
    NSMutableData *init = [NSMutableData dataWithBytes:ftyp length:flen];
    [init appendBytes:moov length:mlen];
    if (_atmosPassthrough && patchDec3(init, flen, init.length)) {
        _audioSummary = [_audioSummary stringByAppendingString:@" (JOC flag added to dec3)"];
        moov = (const uint8_t *)init.bytes + flen; mlen += 2;
    }
    _init = init;

    // Walk traks in order (same order we added streams).
    size_t o = 8; int ti = 0;
    while (o + 8 <= mlen) {
        uint32_t sz = rd32(moov + o);
        if (sz < 8) break;
        if (memcmp(moov + o + 4, "trak", 4) == 0) {
            const uint8_t *trak = moov + o + 8; size_t tl = sz - 8, bl = 0;
            const uint8_t *tkhd = findBox(trak, tl, "tkhd", &bl);
            const uint8_t *mdia = findBox(trak, tl, "mdia", &bl); size_t ml = bl;
            const uint8_t *mdhd = mdia ? findBox(mdia + 8, ml - 8, "mdhd", &bl) : NULL;
            if (!tkhd || !mdhd) return NO;
            uint32_t id = tkhd[8] == 1 ? rd32(tkhd + 8 + 4 + 16) : rd32(tkhd + 8 + 4 + 8);
            uint32_t ts = mdhd[8] == 1 ? rd32(mdhd + 8 + 4 + 16) : rd32(mdhd + 8 + 4 + 8);
            while (ti < 2 && outIndex[ti] < 0) ti++;
            if (ti < 2) { trs[ti]->trackID = id; trs[ti]->timescale = ts; ti++; }
        }
        o += sz;
    }
    return (_v.st < 0 || _v.timescale) && (_a.st < 0 || _a.timescale);
}

// MPEG-TS (and H.264 in AVI) has start codes between NAL units, where MP4 wants lengths.  The muxer
// that writes the init segment converts the parameter sets itself.
- (void)toMP4Video:(PktList *)l {
    const AVCodecParameters *p = _fmt->streams[_v.st]->codecpar;
    const uint8_t *x = p->extradata;
    if (p->codec_id != AV_CODEC_ID_H264 && p->codec_id != AV_CODEC_ID_HEVC) return;
    if (p->extradata_size < 4 || x[0] || x[1] || (x[2] != 1 && (x[2] || x[3] != 1))) return;
    for (int i = 0; i < l->n; i++) {
        AVPacket *q = annexBToAVCC(l->p[i], NO);
        q->opaque = l->p[i]->opaque;
        av_packet_free(&l->p[i]);
        l->p[i] = q;
    }
}

// --- Media segment: moof (one traf per track) + mdat, written directly.
- (NSData *)mediaSegment:(NSUInteger)k {
    if (k >= _nseg) {
        k -= _nseg;
        for (Segmenter *s in _later) { if (k < s->_nseg) return [s mediaSegment:k]; k -= s->_nseg; }
        return nil;
    }
    NSData *cached = [_cache objectForKey:@(k)];
    if (cached) return cached;

    NSData *result;
    BOOL standIn = NO, readFailed;
    @synchronized (self) {
        PktList vl = {0}, al = {0}; int64_t vn, an; BOOL eof;
        [self collect:k video:&vl audio:&al vNext:&vn aNext:&an eof:&eof];
        readFailed = _readFailed;
        if (_vtranscode) {
            PktList ev = {0};
            [self transcodeVideo:&vl next:vn out:&ev params:NULL];
            pl_free(&vl); vl = ev;
        }
        if (_transcode) {
            PktList enc = {0}; int64_t first;
            [self transcodeSegment:k raw:&al eof:eof out:&enc firstSample:&first];
            pl_free(&al); al = enc;
            standIn = _standIn;
        }
        if (!_vtranscode && _v.st >= 0) [self toMP4Video:&vl];
        if (!_transcode && _a.st >= 0 && _fmt->streams[_a.st]->codecpar->codec_id == AV_CODEC_ID_AAC) stripADTS(&al);
        Timing vt = [self timingFor:&_v packets:&vl next:vn video:YES];
        Timing at = [self timingFor:&_a packets:&al next:an video:NO];

        BoxWriter *w = [BoxWriter new];
        NSUInteger moof = [w begin:"moof"];
        NSUInteger mfhd = [w begin:"mfhd"]; [w u32:0]; [w u32:(uint32_t)k + 1]; [w end:mfhd];
        struct { Track *tr; PktList *l; Timing *tm; BOOL video; NSUInteger offsetField; } T[2] = {
            { &_v, &vl, &vt, YES, 0 }, { &_a, &al, &at, NO, 0 } };
        for (int t = 0; t < 2; t++) {
            if (T[t].tr->st < 0 || T[t].l->n == 0) continue;
            NSUInteger traf = [w begin:"traf"];
            NSUInteger tfhd = [w begin:"tfhd"]; [w u32:0x020000]; [w u32:T[t].tr->trackID]; [w end:tfhd];
            NSUInteger tfdt = [w begin:"tfdt"]; [w u32:0x01000000]; [w u64:T[t].tm->baseDts]; [w end:tfdt];
            uint32_t flags = 0x000001 | 0x000100 | 0x000200 | 0x000400 | (T[t].video ? 0x000800 : 0);
            NSUInteger trun = [w begin:"trun"]; [w u32:flags]; [w u32:(uint32_t)T[t].l->n];
            T[t].offsetField = w->d.length; [w u32:0];
            for (int i = 0; i < T[t].l->n; i++) {
                AVPacket *p = T[t].l->p[i];
                [w u32:T[t].tm->dur[i]];
                [w u32:(uint32_t)p->size];
                BOOL sync = !T[t].video || (p->flags & AV_PKT_FLAG_KEY);
                [w u32:sync ? 0x02000000 : 0x01010000];
                if (T[t].video) [w u32:(uint32_t)T[t].tm->cto[i]];
            }
            [w end:trun];
            [w end:traf];
        }
        [w end:moof];
        // mdat
        NSUInteger mdatStart = w->d.length;
        NSUInteger mdat = [w begin:"mdat"];
        for (int t = 0; t < 2; t++) {
            if (T[t].tr->st < 0 || T[t].l->n == 0) continue;
            [w patch32:T[t].offsetField value:(uint32_t)(w->d.length - moof)];
            for (int i = 0; i < T[t].l->n; i++) [w->d appendBytes:T[t].l->p[i]->data length:T[t].l->p[i]->size];
        }
        (void)mdatStart;
        [w end:mdat];

        free(vt.dur); free(vt.cto); free(at.dur); free(at.cto);
        pl_free(&vl); pl_free(&al);
        result = w->d;
    }
    if (!standIn && !readFailed) [_cache setObject:result forKey:@(k)];
    return result;
}

@end
