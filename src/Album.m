#import "Album.h"
#import "SACD.h"
#import "FileInfo.h"
#import "Tracks.h"

@implementation AlbumPart
- (void)dealloc { av_channel_layout_uninit(&layout); }
@end

// Reads samples from one track, which stays open between requests.
@interface TrackReader : NSObject
/// nil if the file can't be read, or no longer decodes to the output format of `like`.
+ (nullable instancetype)readerForPath:(NSString *)path like:(AudioDecoder *)like;
/// Samples [n0, n1) of the track, fewer if it can't deliver them; toEnd: n1 is the track's end.
- (int32_t **)pcmFrom:(int64_t)n0 to:(int64_t)n1 toEnd:(BOOL)toEnd count:(size_t *)count;
@end

@implementation TrackReader {
    NSString *_path;
    AVFormatContext *_fmt;
    int _st;
    AudioDecoder *_dec;
    BOOL _atStart;        // just opened, nothing read yet
}

+ (instancetype)readerForPath:(NSString *)path like:(AudioDecoder *)like {
    TrackReader *r = [[TrackReader alloc] init];
    r->_path = path;
    if (avformat_open_input(&r->_fmt, path.fileSystemRepresentation, NULL, NULL) < 0 || avformat_find_stream_info(r->_fmt, NULL) < 0) return nil;
    r->_st = av_find_best_stream(r->_fmt, AVMEDIA_TYPE_AUDIO, -1, -1, NULL, 0);
    if (r->_st < 0) return nil;
    NSString *msg;
    r->_dec = [AudioDecoder decoderForStream:r->_fmt->streams[r->_st] as714:NO rearQuad:like.isQuad message:&msg];
    // The file may have been replaced since the folder was read.
    if (!r->_dec || ![r->_dec hasSameOutputAs:like]) return nil;
    r->_atStart = YES;
    return r;
}

- (void)dealloc {
    _dec = nil;           // before the stream it refers to
    if (_fmt) avformat_close_input(&_fmt);
}

- (int32_t **)pcmFrom:(int64_t)n0 to:(int64_t)n1 toEnd:(BOOL)toEnd count:(size_t *)count {
    AVRational tb = _fmt->streams[_st]->time_base;
    int64_t s0 = av_rescale_rnd(n0, AV_TIME_BASE, _dec.rate, AV_ROUND_DOWN);
    AudioWindow w = { .from = s0 - kDecodePrerollUs, .to = INT64_MAX, .keepUntimed = YES, .next = AV_NOPTS_VALUE };
    if (!toEnd) w.to = av_rescale_rnd(n1, AV_TIME_BASE, _dec.rate, AV_ROUND_UP) + kDecodeMarginUs;
    // A just-opened file is already at its start (and a one-frame FLAC can't seek back to it).
    if (!_atStart || s0 > 0) seekBefore(_fmt, _path, _st, _st, av_rescale_q(s0 - kSeekMarginUs, AV_TIME_BASE_Q, tb));
    _atStart = NO;

    PktList raw = {0};
    BOOL eof = NO;
    AVPacket *pk = av_packet_alloc();
    while (!w.done) {
        if (av_read_frame(_fmt, pk) < 0) { eof = YES; break; }
        if (pk->stream_index == _st) takeAudio(&w, pk, tb, &raw);
        av_packet_unref(pk);
    }
    av_packet_free(&pk);
    int32_t **pcm = [_dec decode:&raw eof:eof from:n0 to:n1 count:count];
    pl_free(&raw);
    return pcm;
}
@end

NSArray<NSString *> *albumFileTypes(void) { return @[@"wv", @"flac", @"wav", @"dsf"]; }

static NSString *dictTag(const AVFormatContext *f, const char *k) {
    const AVDictionaryEntry *e = av_dict_get(f->metadata, k, NULL, 0);
    return e && e->value[0] ? tagString(e->value) : nil;
}

// Everything the player needs is usually in the header; reading into the audio, over a network for each
// track of an album, is much slower.
static BOOL headerSays(AVFormatContext *f) {
    if (!f->nb_streams || (f->ctx_flags & AVFMTCTX_NOHEADER)) return NO;
    const AVStream *st = f->streams[0];
    for (unsigned i = 1; i < f->nb_streams; i++) if (!(f->streams[i]->disposition & AV_DISPOSITION_ATTACHED_PIC)) return NO;   // else covers
    const AVCodecParameters *p = st->codecpar;
    return p->codec_type == AVMEDIA_TYPE_AUDIO && p->codec_id != AV_CODEC_ID_NONE && p->sample_rate > 0 && p->ch_layout.nb_channels > 0
        && st->duration != AV_NOPTS_VALUE && st->duration > 0;
}

AlbumPart *probePart(NSString *path) {
    AVFormatContext *f = NULL;
    DSFInfo dsf = {0};
    if (isDSF(path) && !readDSF(path, &dsf)) return nil;
    if (avformat_open_input(&f, path.fileSystemRepresentation, NULL, NULL) < 0) return nil;
    if (dsf.bitRate) dsfDescribe(f, &dsf);
    AlbumPart *p = nil;
    int a = !dsf.bitRate && !headerSays(f) && avformat_find_stream_info(f, NULL) < 0 ? -1 : av_find_best_stream(f, AVMEDIA_TYPE_AUDIO, -1, -1, NULL, 0);
    if (a >= 0) {
        AVStream *st = f->streams[a];
        p = [AlbumPart new];
        p->path = path;
        p->dsf = dsf;
        p->codec = st->codecpar->codec_id;
        p->rate = st->codecpar->sample_rate;
        p->bits = st->codecpar->bits_per_raw_sample ?: st->codecpar->bits_per_coded_sample;
        const uint8_t *x = st->codecpar->extradata;   // FLAC: known without decoding only from its STREAMINFO block
        if (!p->bits && p->codec == AV_CODEC_ID_FLAC && st->codecpar->extradata_size >= 34) p->bits = ((x[12] & 1) << 4 | x[13] >> 4) + 1;
        p->heights = heightLayout(st->codecpar, &p->layout);
        if (!p->heights) av_channel_layout_copy(&p->layout, &st->codecpar->ch_layout);
        // The length must be known to the sample, or later tracks would be misplaced.
        BOOL exact = p->rate > 0 && av_cmp_q(st->time_base, (AVRational){1, p->rate}) == 0;
        p->count = exact && st->duration != AV_NOPTS_VALUE ? st->duration : 0;
        p->title = dictTag(f, "title"); p->artist = spacedNames(dictTag(f, "artist"));
        p->album = dictTag(f, "album"); p->albumArtist = spacedNames(commonTag(f, "album_artist"));
        p->year = tagYear(f); p->label = tagLabel(f); p->composer = dictTag(f, "composer");
        p->track = commonTag(f, "track").intValue; p->disc = commonTag(f, "disc").intValue;   // "1/21" -> 1
        if (!p->title) {   // "03 - Name" / "1-03 Name" -> "Name"
            NSString *n = path.lastPathComponent.stringByDeletingPathExtension;
            NSRange r = [n rangeOfString:@"^\\d{1,3}(-\\d{1,3})?([\\s._]+-?|-)\\s*(?=\\S)" options:NSRegularExpressionSearch];
            p->title = r.location == NSNotFound ? n : [n substringFromIndex:NSMaxRange(r)];
        }
    }
    avformat_close_input(&f);
    return p;
}

@implementation Album {
    // Opened on demand, few at a time: apps have a low open-file limit.
    NSMutableDictionary<NSNumber *, TrackReader *> *_readers;
    DSDStream *_dsd;   // reads .dsf files instead
    NSArray<Album *> *_stretches;   // nil: all in one format
}

static const NSUInteger kMaxStretches = 32;   // each keeps a few files open, and apps have a low limit

// With heights all play as 7.1.4, whatever the order of their channels in the file. "5.1" and "5.1(side)" are the
// same to the listener, and many albums mix them: each track's decoder puts its surrounds in the same place.
static BOOL sameFormat(AlbumPart *a, AlbumPart *b) {
    return a->rate == b->rate && a->dsf.bitRate == b->dsf.bitRate && a->heights == b->heights
        && (a->heights || [layoutBrief(&a->layout) isEqualToString:layoutBrief(&b->layout)]);
}
// The difference first: in the library's list the end is cut off.
static NSString *differ(AlbumPart *a, AlbumPart *b) {
    NSString *(^is)(AlbumPart *) = ^(AlbumPart *x) { return x->dsf.bitRate ? [NSString stringWithFormat:@"%@ DSD%d", layoutBrief(&x->layout), dsdMultiple(x->dsf.bitRate)]
        : [NSString stringWithFormat:@"%@ at %.4g kHz", x->heights ? @"7.1.4" : layoutBrief(&x->layout), x->rate / 1000.0]; };
    return [NSString stringWithFormat:@"%@ and %@ can't be played as one album (“%@” and “%@”), unless all tracks have the same album tag and a track number of their own.",
            is(a), is(b), a->path.lastPathComponent, b->path.lastPathComponent];
}

// Composers from the folder's album.txt (docs/converting.md), for files whose tags lack them: COMPOSER.01-05=… for these
// tracks, which wins over a tag; COMPOSER=… for those still without, if it is one name (a list doesn't say who wrote which).
// atmos2wav's numbers count the disc's chapters: the first ones titled "-" were left out, and have no file here.
static void readComposers(NSString *folder, NSArray<AlbumPart *> *parts) {
    NSData *d = [NSData dataWithContentsOfFile:[folder stringByAppendingPathComponent:@"album.txt"]];
    NSString *text = d.length && d.length < 1 << 20 ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
    if (!text) return;
    NSRegularExpression *line = [NSRegularExpression regularExpressionWithPattern:@"^\\uFEFF?COMPOSER(?:\\.(\\d{1,4})(?:-(\\d{1,4}))?)?=[ \\t]*(\\S.*?)\\s*$" options:NSRegularExpressionAnchorsMatchLines error:nil];
    NSRegularExpression *leftOut = [NSRegularExpression regularExpressionWithPattern:@"^\\uFEFF?(\\d{1,4}) -\\r?$" options:NSRegularExpressionAnchorsMatchLines error:nil];
    NSMutableIndexSet *out = [NSMutableIndexSet indexSet];
    for (NSTextCheckingResult *m in [leftOut matchesInString:text options:0 range:NSMakeRange(0, text.length)])
        [out addIndex:(NSUInteger)[text substringWithRange:[m rangeAtIndex:1]].integerValue];
    NSInteger lead = 0;
    while ([out containsIndex:(NSUInteger)lead + 1]) lead++;
    NSString *all = nil;
    for (NSTextCheckingResult *m in [line matchesInString:text options:0 range:NSMakeRange(0, text.length)]) {
        NSString *name = [text substringWithRange:[m rangeAtIndex:3]];
        if ([m rangeAtIndex:1].location == NSNotFound) { all = [name containsString:@";"] ? nil : name; continue; }
        NSInteger a = [text substringWithRange:[m rangeAtIndex:1]].integerValue;
        NSInteger b = [m rangeAtIndex:2].location == NSNotFound ? a : [text substringWithRange:[m rangeAtIndex:2]].integerValue;
        for (NSInteger i = MAX(a - lead, 1); i <= MIN(b - lead, (NSInteger)parts.count); i++) parts[(NSUInteger)i - 1]->composer = name;
    }
    for (AlbumPart *p in parts) if (!p->composer.length) p->composer = all;
}

+ (BOOL)onlyFoldersIn:(NSString *)folder {
    BOOL any = NO;
    for (NSURL *u in [NSFileManager.defaultManager contentsOfDirectoryAtURL:[NSURL fileURLWithPath:folder isDirectory:YES]
            includingPropertiesForKeys:@[NSURLIsDirectoryKey] options:NSDirectoryEnumerationSkipsHiddenFiles error:nil]) {
        if ([albumFileTypes() containsObject:u.pathExtension.lowercaseString] || [SACDisc isImage:u.path]) return NO;
        NSNumber *dir = nil;
        if (!any && [u getResourceValue:&dir forKey:NSURLIsDirectoryKey error:nil]) any = dir.boolValue;
    }
    return any;
}

// A folder may hold an album twice (e.g. one .wv plus WAVs cut from it), so only one
// file type is used: the one with most files.
+ (instancetype)albumInFolder:(NSString *)folder single:(NSString **)single message:(NSString **)message {
    NSMutableArray<NSString *> *names = nil;
    NSArray *all = [NSFileManager.defaultManager contentsOfDirectoryAtPath:folder error:nil];
    for (NSString *ext in albumFileTypes()) {
        NSMutableArray *m = [NSMutableArray array];
        for (NSString *n in all) if (![n hasPrefix:@"."] && [n.pathExtension.lowercaseString isEqualToString:ext]) [m addObject:n];
        if (m.count > names.count) names = m;
    }
    if (!names.count) {
        NSMutableArray<NSString *> *images = [NSMutableArray array];
        for (NSString *n in all) if (![n hasPrefix:@"."] && [SACDisc isImage:n]) [images addObject:n];
        if (images.count == 1) { *single = [folder stringByAppendingPathComponent:images[0]]; return nil; }
        if (images.count) { *message = @"This folder has several disc images. Open one of them."; return nil; }
        *message = [self onlyFoldersIn:folder] ? @"This folder has no tracks of its own. Open one of the folders in it."
                                               : @"This folder has no WavPack, FLAC, WAV or DSF files and no SACD image.";
        return nil;
    }
    if (names.count > 999) { *message = @"This folder has too many files to play as an album."; return nil; }
    [names sortUsingSelector:@selector(localizedStandardCompare:)];
    if (names.count == 1) { *single = [folder stringByAppendingPathComponent:names[0]]; return nil; }

    NSMutableArray<AlbumPart *> *parts = [NSMutableArray array];
    NSMutableSet *slots = [NSMutableSet set], *titles = [NSMutableSet set];
    BOOL untitled = NO;
    AlbumPart *other = nil;   // the first in another format
    // Several at once: on a share most of the time is waiting.
    NSMutableArray *found = [NSMutableArray array];
    for (NSUInteger i = 0; i < names.count; i++) [found addObject:NSNull.null];
    dispatch_semaphore_t slots4 = dispatch_semaphore_create(4);
    dispatch_group_t group = dispatch_group_create();
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    for (NSUInteger i = 0; i < names.count; i++) {
        dispatch_semaphore_wait(slots4, DISPATCH_TIME_FOREVER);
        dispatch_group_async(group, queue, ^{
            @autoreleasepool {
                AlbumPart *p = probePart([folder stringByAppendingPathComponent:names[i]]);
                if (p) @synchronized (found) { found[i] = p; }
            }
            dispatch_semaphore_signal(slots4);
        });
    }
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    for (NSUInteger i = 0; i < names.count; i++) {
        NSString *n = names[i];
        AlbumPart *p = found[i] == NSNull.null ? nil : found[i];
        if (!p) { *message = [NSString stringWithFormat:@"“%@” could not be read.", n]; return nil; }
        if (p->count <= 0) { *message = [NSString stringWithFormat:@"The exact length of “%@” is unknown, so the folder can't be played as an album.", n]; return nil; }
        if (!other && parts.count && !sameFormat(parts[0], p)) other = p;
        if (p->album.length) [titles addObject:p->album.precomposedStringWithCanonicalMapping];
        untitled |= !p->album.length;
        if (p->track > 0) [slots addObject:@(p->disc * 10000 + p->track)];
        [parts addObject:p];
    }
    // Disc and track tags decide the order if every file has a place of its own, else file names.
    const BOOL numbered = slots.count == parts.count;
    // Some shops sell albums in several sample rates: each work as it was recorded. But files that only happen to
    // lie together, or the same music in two formats, are no album: the tags must say so.
    if (other && (!numbered || untitled || titles.count != 1)) {
        *message = differ(parts[0], other);
        return nil;
    }
    if (numbered)
        [parts sortUsingComparator:^NSComparisonResult(AlbumPart *a, AlbumPart *b) {
            return [@(a->disc * 10000 + a->track) compare:@(b->disc * 10000 + b->track)];
        }];
    readComposers(folder, parts);
    NSMutableArray<Album *> *stretches = [NSMutableArray array];
    double at = 0;
    for (NSUInteger i = 0, k; i < parts.count; i = k) {
        for (k = i + 1; k < parts.count && sameFormat(parts[i], parts[k]); ) k++;
        if (stretches.count == kMaxStretches) { *message = @"The format changes too often from track to track to play this folder as an album."; return nil; }
        Album *s = [[Album alloc] initWithFolder:folder parts:[parts subarrayWithRange:NSMakeRange(i, k - i)] at:at];
        if (!s) { *message = @"Could not open the DSD decoder."; return nil; }
        [stretches addObject:s];
        at += s.duration;
    }
    if (stretches.count == 1) return stretches[0];
    Album *whole = [[Album alloc] init];
    whole->_folder = folder;
    whole->_parts = parts;
    whole->_duration = at;
    whole->_stretches = stretches;
    return whole;
}

- (NSArray<Album *> *)stretches { return _stretches ?: @[self]; }

// Tracks of one format; the first starts at `at` seconds in the whole album.
- (nullable instancetype)initWithFolder:(NSString *)folder parts:(NSArray<AlbumPart *> *)parts at:(double)at {
    if (!(self = [super init])) return nil;
    if (parts[0]->dsf.bitRate) {
        // One stretch of bits: a track may start between two samples of the PCM.
        NSMutableData *infos = [NSMutableData data];
        int64_t bytes = 0;
        for (AlbumPart *p in parts) {
            [infos appendBytes:&p->dsf length:sizeof p->dsf];
            p->first = dsdSamples(p->dsf.bitRate, bytes);
            bytes += p->dsf.bytes;
            p->count = dsdSamples(p->dsf.bitRate, bytes) - p->first;
        }
        _dsd = [[DSDStream alloc] initWithPaths:[parts valueForKey:@"path"] infos:infos.bytes];
        if (!_dsd) return nil;
        _samples = _dsd.samples;
    } else for (AlbumPart *p in parts) { p->first = _samples; _samples += p->count; }
    _folder = folder;
    _parts = parts;
    _rate = parts[0]->rate;
    _duration = _samples / (double)_rate;
    for (AlbumPart *p in parts) p->start = at + p->first / (double)_rate;
    _readers = [NSMutableDictionary dictionary];
    return self;
}

- (nullable TrackReader *)readerForPart:(NSUInteger)i like:(AudioDecoder *)like {
    TrackReader *r = _readers[@(i)];
    if (r) return r;
    for (NSNumber *k in _readers.allKeys)   // keep the neighbors only
        if (k.unsignedIntegerValue + 1 < i || k.unsignedIntegerValue > i + 1) [_readers removeObjectForKey:k];
    r = [TrackReader readerForPath:_parts[i]->path like:like];
    if (r) _readers[@(i)] = r;
    return r;
}

- (int32_t **)pcmFrom:(int64_t)n0 to:(int64_t)n1 like:(AudioDecoder *)like missing:(BOOL *)missing {
    if (_dsd) return [_dsd pcmFrom:n0 to:n1 layout:like.layout missing:missing];
    const int nch = like.layout->nb_channels;
    if (n1 <= n0) return NULL;
    int32_t **pcm = calloc((size_t)nch, sizeof(int32_t *));
    for (int c = 0; c < nch; c++) pcm[c] = calloc((size_t)(n1 - n0), sizeof(int32_t));
    for (NSUInteger i = 0; i < _parts.count; i++) {
        AlbumPart *p = _parts[i];
        int64_t a = MAX(n0, p->first), b = MIN(n1, p->first + p->count);
        if (a >= b) continue;
        size_t got = 0;
        // A short read (network trouble, a file that can't seek) is retried once, reopened.
        for (int try = 0; try < 2 && (int64_t)got < b - a; try++) {
            if (try) [_readers removeObjectForKey:@(i)];
            TrackReader *r = [self readerForPart:i like:like];
            if (!r) continue;
            int64_t la = a - p->first, lb = b - p->first;
            int32_t **x = [r pcmFrom:la to:lb toEnd:lb >= p->count count:&got];
            for (int c = 0; x && c < nch; c++) if (got) memcpy(pcm[c] + (a - n0), x[c], got * sizeof(int32_t));
            freePCM(x, nch);
        }
        if ((int64_t)got < b - a) {
            *missing = YES;
            NSLog(@"PlayAtmos: %@: %lld samples missing, played as silence", p->path.lastPathComponent, b - a - (int64_t)got);
        }
    }
    return pcm;
}
@end
