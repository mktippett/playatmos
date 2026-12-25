#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <libavutil/intreadwrite.h>
#import "Segmenter.h"
#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavutil/avutil.h>
#include <libavutil/pixdesc.h>
#include <libavutil/dovi_meta.h>
#include <libavutil/mastering_display_metadata.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>
#include <fcntl.h>
#include <errno.h>

// ---------------------------------------------------------------------------
// Tunables
static const double kTargetSegmentSeconds = 6.0;
// Constant presentation offset added to every output timestamp.  Decode
// timestamps of video are synthesised from sorted PTS, so PTS must lead DTS
// by at least the B-frame reorder depth for composition offsets to stay >= 0.
static const int64_t kPresentationOffsetUs = 500000;
// How far before a segment's start we seek, so interleaved audio that
// precedes the video keyframe in the file is not missed.
static const int64_t kSeekMarginUs = 2000000;

// ---------------------------------------------------------------------------
// Small growable packet list
typedef struct { AVPacket **p; int n, cap; } PktList;
static void pl_push(PktList *l, AVPacket *pk) {
    if (l->n == l->cap) { l->cap = l->cap ? l->cap * 2 : 256; l->p = realloc(l->p, sizeof(AVPacket *) * l->cap); }
    l->p[l->n++] = pk;
}
static void pl_free(PktList *l) { for (int i = 0; i < l->n; i++) av_packet_free(&l->p[i]); free(l->p); *l = (PktList){0}; }
// Container metadata strings: UTF-8 per spec, but older files (AVI) may carry Latin-1,
// where @(s) would give nil. Latin-1 decoding never fails.
static NSString *tagString(const char *s) {
    if (!s) return nil;
    return [NSString stringWithUTF8String:s] ?: [NSString stringWithCString:s encoding:NSISOLatin1StringEncoding];
}

static int cmp_i64(const void *a, const void *b) { int64_t x = *(const int64_t *)a, y = *(const int64_t *)b; return (x > y) - (x < y); }

// ---------------------------------------------------------------------------
// Big-endian box writer
@interface BoxWriter : NSObject { @public NSMutableData *d; }
@end
@implementation BoxWriter
- (instancetype)init { if ((self = [super init])) d = [NSMutableData data]; return self; }
- (void)u8:(uint8_t)v { [d appendBytes:&v length:1]; }
- (void)u32:(uint32_t)v { uint32_t b = CFSwapInt32HostToBig(v); [d appendBytes:&b length:4]; }
- (void)u64:(uint64_t)v { uint64_t b = CFSwapInt64HostToBig(v); [d appendBytes:&b length:8]; }
- (NSUInteger)begin:(const char *)type { NSUInteger at = d.length; [self u32:0]; [d appendBytes:type length:4]; return at; }
- (void)end:(NSUInteger)at { uint32_t sz = CFSwapInt32HostToBig((uint32_t)(d.length - at)); [d replaceBytesInRange:NSMakeRange(at, 4) withBytes:&sz]; }
- (void)patch32:(NSUInteger)at value:(uint32_t)v { uint32_t b = CFSwapInt32HostToBig(v); [d replaceBytesInRange:NSMakeRange(at, 4) withBytes:&b]; }
@end

static uint32_t rd32(const uint8_t *p) { return (uint32_t)p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3]; }

// Find a child box of the given type inside [p, p+len).  Returns pointer to box start.
static const uint8_t *findBox(const uint8_t *p, size_t len, const char *type, size_t *boxLen) {
    size_t o = 0;
    while (o + 8 <= len) {
        uint32_t sz = rd32(p + o);
        if (sz < 8 || o + sz > len) return NULL;
        if (memcmp(p + o + 4, type, 4) == 0) { *boxLen = sz; return p + o; }
        o += sz;
    }
    return NULL;
}

// ---------------------------------------------------------------------------
// Dolby Reference Player (optional, never bundled)
//
// DRP ships Dolby's TrueHD/Atmos decoder as GStreamer plugins plus its own
// gst-launch-1.0.  Its binaries are x86_64, so it runs as a separate process
// (under Rosetta), reading TrueHD on stdin and writing PCM on stdout.
// PLAYATMOS_DRP=0 disables it; PLAYATMOS_DRP=<path to the .app> overrides the location.
static NSString *drpResources(NSString *app) {
    return [app stringByAppendingPathComponent:@"Contents/Frameworks/GStreamer.framework/Versions/1_16/Resources"];
}

static NSString *findDRP(void) {
    const char *env = getenv("PLAYATMOS_DRP");
    if (env && !strcmp(env, "0")) return nil;
    NSMutableArray<NSString *> *cands = [NSMutableArray array];
    if (env && env[0] && strcmp(env, "1")) [cands addObject:@(env)];
    [cands addObjectsFromArray:@[@"/Applications/Dolby/Dolby Reference Player.app", @"/Applications/Dolby Reference Player.app",
                                 [NSHomeDirectory() stringByAppendingPathComponent:@"Applications/Dolby/Dolby Reference Player.app"]]];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *app in cands) {
        NSString *dec = [app stringByAppendingPathComponent:@"Contents/PlugIns/gst-plugins/libdlbtruehddec.dylib"];
        if ([fm isExecutableFileAtPath:[drpResources(app) stringByAppendingPathComponent:@"bin/gst-launch-1.0"]] && [fm fileExistsAtPath:dec]) return app;
    }
    return nil;
}

static BOOL isAtmosTrueHD(const AVCodecParameters *p) {
    return p->codec_id == AV_CODEC_ID_TRUEHD && p->profile == AV_PROFILE_TRUEHD_ATMOS;
}

// DRPStream: one continuous DRP decode of a file's TrueHD track.  DRP renders the
// Atmos (16-channel) presentation only when decoding from the stream's first access
// unit: it refuses every later major sync (tested: none of 1,124 in two minutes of
// music), and splicing the stream's start onto a later point gives digital silence.
// So one process decodes from the start, at ~27x real time, into a window of 7.1.4
// PCM around the most recently requested position.  Requests the window can't serve
// soon (a seek far ahead, or back past the window, which restarts the decode from
// the start) get nil, and the caller serves the bed instead.
static const int kFrameBytes = 36;                 // one 7.1.4 frame as 24-bit PCM
static const int64_t kDrpAheadFrames = 40 * 48000;  // decode at most this far past the request
// Keep this much before it: the latest request runs ~15 s ahead of the playhead, so
// skips back of up to ~100 s stay in the window (a restart would mean minutes of bed
// deep into a film).  Window ~160 s x 1.7 MB/s = ~280 MB.
static const int64_t kDrpBehindFrames = 120 * 48000;
static const int64_t kDrpCatchupFrames = 60 * 48000;// wait for the decoder (~2 s) when it is at most this far behind

@interface DRPStream : NSObject
- (instancetype)initWithApp:(NSString *)app path:(NSString *)path stream:(int)st firstFrame:(int64_t)p0;
/// 24-bit 7.1.4 frames (FFmpeg order) for [n0, n1), n1 = INT64_MAX for "to the end".
/// Waits up to `timeout` s for the decoder; nil when they aren't available.
- (nullable NSData *)framesFrom:(int64_t)n0 to:(int64_t)n1 wait:(double)timeout;
- (void)stop;
/// The decoder ended without producing any audio (DRP or Rosetta unusable).
@property (readonly) BOOL failed;
@end

@implementation DRPStream {
    NSString *_app, *_path;
    int _st;
    int64_t _p0;            // position (in frames) of the stream's first access unit
    NSCondition *_cv;       // guards everything below
    unsigned _gen;          // decode generation; threads of an older one exit
    NSTask *_task;
    NSMutableData *_buf;    // frames [_bufStart, _decoded)
    int64_t _bufStart, _decoded;
    int64_t _want;          // start of the most recent request
    BOOL _ended, _complete, _fedAll, _everOutput, _stopping;
}

- (instancetype)initWithApp:(NSString *)app path:(NSString *)path stream:(int)st firstFrame:(int64_t)p0 {
    if ((self = [super init])) {
        _app = app; _path = path; _st = st; _p0 = p0;
        _cv = [NSCondition new];
        _buf = [NSMutableData data];
        [_cv lock]; [self launchLocked]; [_cv unlock];
    }
    return self;
}

- (BOOL)failed { [_cv lock]; BOOL f = _ended && !_everOutput; [_cv unlock]; return f; }

- (void)stop {
    [_cv lock];
    _stopping = YES; _gen++;
    if (_task.isRunning) [_task terminate];
    _task = nil;
    [_cv broadcast];
    [_cv unlock];
}

// Start (or restart) decoding from the first access unit.  Called with _cv held.
- (void)launchLocked {
    if (_task.isRunning) [_task terminate];
    unsigned gen = ++_gen;
    _buf.length = 0; _bufStart = _decoded = _p0;
    _ended = _complete = _fedAll = NO;
    NSString *res = drpResources(_app);
    NSString *cache = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"PlayAtmos"];
    [NSFileManager.defaultManager createDirectoryAtPath:cache withIntermediateDirectories:YES attributes:nil error:nil];
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:[res stringByAppendingPathComponent:@"bin/gst-launch-1.0"]];
    task.arguments = @[@"-q", @"fdsrc", @"fd=0", @"!", @"dlbtruehdparse", @"align-major-sync=false", @"!",
                       @"dlbaudiodecbin", @"truehddec-presentation=16", @"out-ch-config=7.1.4", @"truehddec-drc-mode=disabled", @"!",
                       @"audio/x-raw,format=S32LE,channels=12", @"!", @"fdsink", @"fd=1"];
    // Only DRP's own GStreamer: plugins from the bundle, and a registry cache of our
    // own (built on first use, which takes ~15 s once).
    task.environment = @{ @"GST_PLUGIN_SYSTEM_PATH_1_0": [res stringByAppendingPathComponent:@"lib/gstreamer-1.0"],
                          @"GST_PLUGIN_PATH_1_0": [_app stringByAppendingPathComponent:@"Contents/PlugIns/gst-plugins"],
                          @"GST_PLUGIN_SCANNER": [res stringByAppendingPathComponent:@"libexec/gst-plugin-scanner"],
                          @"GST_REGISTRY_1_0": [cache stringByAppendingPathComponent:@"drp_gst_registry.bin"] };
    NSPipe *in = [NSPipe pipe], *out = [NSPipe pipe];
    task.standardInput = in; task.standardOutput = out;
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    if (![task launchAndReturnError:nil]) { _ended = YES; [_cv broadcast]; return; }
    _task = task;
    NSFileHandle *wh = in.fileHandleForWriting, *rh = out.fileHandleForReading;
    fcntl(wh.fileDescriptor, F_SETNOSIGPIPE, 1);   // DRP exiting early must not kill us with SIGPIPE
    [NSThread detachNewThreadWithBlock:^{ [self feed:gen to:wh]; }];
    [NSThread detachNewThreadWithBlock:^{ [self read:gen from:rh task:task]; }];
}

- (BOOL)current:(unsigned)gen { [_cv lock]; BOOL c = gen == _gen && !_stopping; [_cv unlock]; return c; }

// Feeder: every packet of the TrueHD stream, in file order, from its first one.
- (void)feed:(unsigned)gen to:(NSFileHandle *)wh {
    AVFormatContext *f = NULL;
    BOOL all = NO;
    if (avformat_open_input(&f, _path.fileSystemRepresentation, NULL, NULL) >= 0 && avformat_find_stream_info(f, NULL) >= 0 && _st < (int)f->nb_streams) {
        for (unsigned i = 0; i < f->nb_streams; i++) f->streams[i]->discard = (int)i == _st ? AVDISCARD_DEFAULT : AVDISCARD_ALL;
        AVPacket *pk = av_packet_alloc();
        int fd = wh.fileDescriptor, n = 0;
        for (;;) {
            if (av_read_frame(f, pk) < 0) { all = YES; break; }
            BOOL ok = YES;
            if (pk->stream_index == _st) {
                const uint8_t *b = pk->data; size_t left = (size_t)pk->size;
                while (left) {
                    ssize_t w = write(fd, b, left);
                    if (w < 0 && errno == EINTR) continue;
                    if (w <= 0) { ok = NO; break; }
                    b += w; left -= (size_t)w;
                }
            }
            av_packet_unref(pk);
            if (!ok || ((++n & 255) == 0 && ![self current:gen])) break;
        }
        av_packet_free(&pk);
    }
    if (f) avformat_close_input(&f);
    [wh closeFile];
    [_cv lock];
    if (gen == _gen) _fedAll = all;
    [_cv unlock];
}

// Reader: DRP's S32 frames (L R C LFE Ls Rs Lrs Rrs Ltf Rtf Ltr Rtr) become 24-bit
// frames in FFmpeg's 7.1.4 order (FL FR FC LFE BL BR SL SR TFL TFR TBL TBR).
- (void)read:(unsigned)gen from:(NSFileHandle *)rh task:(NSTask *)task {
    static const int src[12] = { 0, 1, 2, 3, 6, 7, 4, 5, 8, 9, 10, 11 };
    enum { kChunk = 2048 };
    uint8_t *in = malloc(48 * kChunk), *conv = malloc(kFrameBytes * kChunk);
    size_t have = 0;
    int fd = rh.fileDescriptor;
    for (;;) {
        ssize_t n = read(fd, in + have, 48 * kChunk - have);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        have += (size_t)n;
        size_t frames = have / 48;
        if (!frames) continue;
        [_cv lock];
        BOOL skip = gen == _gen && _decoded + (int64_t)frames <= _want - kDrpBehindFrames;
        [_cv unlock];
        const int32_t *s = (const int32_t *)in; uint8_t *d = conv;
        if (!skip)   // a chunk wholly before the window is dropped unconverted
            for (size_t j = 0; j < frames; j++, s += 12)
                for (int c = 0; c < 12; c++) {
                    uint32_t v = (uint32_t)s[src[c]];
                    *d++ = (uint8_t)(v >> 8); *d++ = (uint8_t)(v >> 16); *d++ = (uint8_t)(v >> 24);
                }
        if (![self deliver:skip ? NULL : conv frames:(int64_t)frames gen:gen]) break;
        memmove(in, in + frames * 48, have - frames * 48);
        have -= frames * 48;
    }
    free(in); free(conv);
    [rh closeFile];
    if (task.isRunning && ![self current:gen]) [task terminate];
    [task waitUntilExit];
    [_cv lock];
    if (gen == _gen) {
        _ended = YES;
        _complete = _fedAll && task.terminationStatus == 0;
        [_cv broadcast];
    }
    [_cv unlock];
}

- (BOOL)deliver:(const uint8_t *)conv frames:(int64_t)n gen:(unsigned)gen {
    [_cv lock];
    // Back-pressure: stop reading (DRP then blocks) once far enough past the request.
    while (gen == _gen && !_stopping && _decoded >= _want + kDrpAheadFrames) [_cv wait];
    if (gen != _gen || _stopping) { [_cv unlock]; return NO; }
    int64_t keepFrom = _want - kDrpBehindFrames;
    int64_t first = MAX(_decoded, keepFrom);
    if (first >= _decoded + n || !conv) {      // all before the window: skip ahead
        _buf.length = 0; _bufStart = _decoded + n;
    } else {
        // The buffer must stay contiguous: if the window now starts inside this chunk,
        // everything older is out of it anyway.
        if (_buf.length == 0 || first > _decoded) { _buf.length = 0; _bufStart = first; }
        [_buf appendBytes:conv + (first - _decoded) * kFrameBytes length:(NSUInteger)((_decoded + n - first) * kFrameBytes)];
    }
    _decoded += n;
    _everOutput = YES;
    // Drop what fell out of the window, in large steps (each one moves the buffer).
    if (_bufStart < keepFrom - 10 * 48000) {
        int64_t drop = MIN(keepFrom - _bufStart, _decoded - _bufStart);
        [_buf replaceBytesInRange:NSMakeRange(0, (NSUInteger)(drop * kFrameBytes)) withBytes:NULL length:0];
        _bufStart += drop;
    }
    [_cv broadcast];
    [_cv unlock];
    return YES;
}

- (NSData *)framesFrom:(int64_t)n0 to:(int64_t)n1 wait:(double)timeout {
    [_cv lock];
    NSData *res = nil;
    if (_stopping) { [_cv unlock]; return nil; }
    _want = n0;
    [_cv broadcast];   // the reader may skip ahead or resume
    // Before the stream's first frame counts as the window's start (silence there).
    int64_t lo = _bufStart == _p0 ? MIN(n0, _p0) : _bufStart;
    if (n0 < lo && !(_ended && !_everOutput)) {
        // Before the window: decoding has to start over from the beginning.
        [self launchLocked];
        _want = n0;
        [_cv unlock];
        return nil;
    }
    BOOL toEnd = n1 == INT64_MAX;
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    // Wait only if the decoder is close; far behind (after a seek) the bed plays meanwhile.
    if (n0 - _decoded <= kDrpCatchupFrames)
        while (!_stopping && !_ended && (toEnd || _decoded < n1) && [_cv waitUntilDate:deadline]) ;
    int64_t end = toEnd ? (_complete ? _decoded : INT64_MAX) : n1;
    if (getenv("PLAYATMOS_DRP_DEBUG"))
        fprintf(stderr, "[drp] request %.1f s: decoder at %.1f s, window from %.1f s -> %s\n", n0 / 48000.0, _decoded / 48000.0,
                _bufStart / 48000.0, (end != INT64_MAX && _decoded >= end && n0 >= lo) ? "atmos" : "bed");
    if (!_stopping && end != INT64_MAX && _decoded >= end && n0 >= lo && end > n0) {
        NSMutableData *d = [NSMutableData dataWithLength:(NSUInteger)((MIN(end, _bufStart) > n0 ? MIN(end, _bufStart) - n0 : 0) * kFrameBytes)];
        int64_t from = MAX(n0, _bufStart);
        if (end > from) [d appendData:[_buf subdataWithRange:NSMakeRange((NSUInteger)((from - _bufStart) * kFrameBytes), (NSUInteger)((end - from) * kFrameBytes))]];
        res = d;
    }
    [_cv unlock];
    return res;
}
@end

// ---------------------------------------------------------------------------
typedef struct {
    int st;              // input stream index (-1 if absent)
    AVRational tb;       // input time base
    uint32_t trackID;    // output track id (from generated moov)
    uint32_t timescale;  // output media timescale (from generated moov)
    int frameSize;       // audio samples per packet when constant (0 otherwise)
} Track;

// One file of an album (a folder of tracks): where it lies on the album's timeline.
@interface AlbumPart : NSObject {
@public
    NSString *path, *title, *artist, *album, *albumArtist;
    int disc, track;
    enum AVCodecID codec;
    int rate;
    AVChannelLayout layout;
    int64_t first, count;     // samples
}
@end
@implementation AlbumPart
- (void)dealloc { av_channel_layout_uninit(&layout); }
@end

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
    AVCodecContext *_dec;
    AVChannelLayout _outLayout;
    int _outRate;
    // TrueHD Atmos with the Dolby Reference Player installed: its decoder renders the
    // objects to 7.1.4, carried to AVPlayer as 12-channel 24-bit PCM ('ipcm').
    BOOL _drp;
    NSString *_drpApp;
    DRPStream *_drpStream;
    // Audio track sent as 12-channel 24-bit PCM: DRP's output, or a source that is
    // already 7.1.4 (WAV, WavPack), whose heights ALAC could not carry.
    BOOL _pcm714;
    // Album: the parts in playing order (nil for a single file). Segments are filled from
    // whichever parts they span, through one light Segmenter per part, opened on demand
    // (few at a time: apps have a low open-file limit). _fmt is the first part.
    NSArray<AlbumPart *> *_parts;
    NSString *_folder;
    int64_t _albumSamples;
    NSMutableDictionary<NSNumber *, Segmenter *> *_partReaders;
    BOOL _atStart;        // part reader: just opened, nothing read yet
    // The last transcoded segment has stand-in audio: the bed instead of Atmos, or silence
    // for album samples that could not be read.  Not cached, so a later request tries again.
    BOOL _standIn;
    BOOL _initializing;   // building the init segment
    // Leading-gap filler for passthrough E-AC-3/AC-3 whose audio starts after the
    // video: AVPlayer will not start until every track has data, so it would skip
    // the opening.  Silent frames (one encoded frame, repeated) cover the gap.
    AVPacket *_silence;
    int64_t _firstAudioPts, _silenceDur;   // audio time base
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

static NSString *codecBrief(enum AVCodecID c) {
    switch (c) {
        case AV_CODEC_ID_EAC3: return @"E-AC-3";
        case AV_CODEC_ID_AC3: return @"AC-3";
        case AV_CODEC_ID_TRUEHD: return @"TrueHD";
        case AV_CODEC_ID_DTS: return @"DTS";
        default: return [@(avcodec_get_name(c)) uppercaseString];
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

+ (instancetype)segmenterWithPath:(NSString *)path error:(NSError **)error {
    Segmenter *s = [[Segmenter alloc] init];
    s->_path = path;
    NSString *msg = [s open];
    if (msg) { if (error) *error = mkerr(msg); return nil; }
    return s;
}

- (void)dealloc {
    [_drpStream stop];
    if (_vdec) avcodec_free_context(&_vdec);
    if (_sws) sws_freeContext(_sws);
    if (_silence) av_packet_free(&_silence);
    if (_dec) avcodec_free_context(&_dec);
    av_channel_layout_uninit(&_outLayout);
    if (_fmt) avformat_close_input(&_fmt);
    free(_starts);
}

- (NSString *)open {
    av_log_set_level(AV_LOG_ERROR);
    BOOL isDir = NO;
    if ([NSFileManager.defaultManager fileExistsAtPath:_path isDirectory:&isDir] && isDir) {
        NSString *e = [self findAlbum];
        if (e) return e;
    }
    // Analyse further than FFmpeg's default (~5 s): some files start their audio
    // late (e.g. at 9 s), and E-AC-3 Atmos (JOC) is only detected by decoding a frame.
    AVDictionary *oo = NULL;
    av_dict_set(&oo, "analyzeduration", "30000000", 0);   // 30 s
    av_dict_set(&oo, "probesize", "100000000", 0);         // 100 MB
    int orc = avformat_open_input(&_fmt, _path.fileSystemRepresentation, NULL, &oo);
    av_dict_free(&oo);
    if (orc < 0) return @"Could not open file.";
    if (avformat_find_stream_info(_fmt, NULL) < 0) return @"Could not read stream info.";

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
    if (_v.st < 0 && _a.st < 0) return @"No playable video or audio stream (supported: H.264/HEVC/AV1 video; E-AC-3, AC-3, AAC audio).";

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
            NSString *e = [self setupTranscode];
            if (e) return e;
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
    [self readTags];
    _duration = _fmt->duration > 0 ? _fmt->duration / (double)AV_TIME_BASE : 0;
    if (_parts) {
        _duration = _albumSamples / (double)_outRate;
        AlbumPart *p = _parts[0];
        _album = p->album ?: _folder.lastPathComponent;
        _title = _album;
        _artist = p->albumArtist ?: p->artist;
    }
    if (_duration <= 0) return @"File has unknown duration.";
    [self buildSegments];

    [self prepareLeadingSilence];
    _cache = [NSCache new];
    _cache.countLimit = 6;
    if (![self buildInit]) return @"Could not generate MP4 initialization segment.";
    _fileInfo = [self describeFile];
    NSMutableArray *ch = [NSMutableArray array];
    for (unsigned i = 0; i < _fmt->nb_chapters; i++) {
        const AVChapter *c = _fmt->chapters[i];
        const AVDictionaryEntry *e = av_dict_get(c->metadata, "title", NULL, 0);
        double t = c->start * av_q2d(c->time_base);
        // Skip out-of-order entries and the end marker some discs have.
        if (t >= _duration - 0.5 || (ch.count && t <= ((MediaTrack *)ch.lastObject).start)) continue;
        int n = (int)ch.count + 1;
        [ch addObject:[[MediaTrack alloc] initWithNumber:n title:e && e->value[0] ? tagString(e->value) : [NSString stringWithFormat:@"Chapter %d", n]
                                               performer:nil start:MAX(0, t)]];
    }
    if (_parts) {
        [ch removeAllObjects];
        for (AlbumPart *p in _parts)
            [ch addObject:[[MediaTrack alloc] initWithNumber:(int)ch.count + 1 title:p->title
                                                   performer:[p->artist isEqualToString:_artist ?: @""] ? nil : p->artist
                                                       start:p->first / (double)_outRate]];
    }
    _chapters = ch;
    return nil;
}

// --- File info (File ▸ Info) --------------------------------------------------
// Bitrate of a stream: codec parameters, else the Matroska statistics tag
// mkvmerge writes ("BPS", possibly with a language suffix).
static int64_t streamBitrate(const AVStream *st) {
    if (st->codecpar->bit_rate > 0) return st->codecpar->bit_rate;
    const AVDictionaryEntry *e = av_dict_get(st->metadata, "BPS", NULL, AV_DICT_IGNORE_SUFFIX);
    return e ? strtoll(e->value, NULL, 10) : 0;
}

static NSString *sizeString(long long b) {
    return [NSByteCountFormatter stringFromByteCount:b countStyle:NSByteCountFormatterCountStyleFile];
}

static const AVPacketSideData *sideData(const AVCodecParameters *p, enum AVPacketSideDataType t) {
    for (int k = 0; k < p->nb_coded_side_data; k++) if (p->coded_side_data[k].type == t) return &p->coded_side_data[k];
    return NULL;
}

// Second line of a video stream's entry: shape, scan, color and HDR metadata.
static NSString *videoDetails(const AVStream *st) {
    const AVCodecParameters *p = st->codecpar;
    NSMutableArray *f = [NSMutableArray array];
    AVRational sar = st->sample_aspect_ratio.num ? st->sample_aspect_ratio : p->sample_aspect_ratio;
    if (!sar.num || !sar.den) sar = (AVRational){1, 1};
    if (p->width > 0 && p->height > 0) {
        AVRational dar;
        av_reduce(&dar.num, &dar.den, (int64_t)p->width * sar.num, (int64_t)p->height * sar.den, 1 << 20);
        double r = av_q2d(dar);
        [f addObject:[NSString stringWithFormat:@"DAR %.2f:1%@", r, sar.num != sar.den ? @" (anamorphic)" : @""]];
    }
    if (p->field_order == AV_FIELD_PROGRESSIVE) [f addObject:@"progressive"];
    else if (p->field_order != AV_FIELD_UNKNOWN) [f addObject:p->field_order == AV_FIELD_TT || p->field_order == AV_FIELD_TB ? @"interlaced, top field first" : @"interlaced, bottom field first"];
    if (p->color_primaries != AVCOL_PRI_UNSPECIFIED || p->color_trc != AVCOL_TRC_UNSPECIFIED || p->color_space != AVCOL_SPC_UNSPECIFIED)
        [f addObject:[NSString stringWithFormat:@"color %s/%s/%s, %s range", av_color_primaries_name(p->color_primaries) ?: "?",
                      av_color_transfer_name(p->color_trc) ?: "?", av_color_space_name(p->color_space) ?: "?",
                      p->color_range == AVCOL_RANGE_JPEG ? "full" : p->color_range == AVCOL_RANGE_MPEG ? "limited" : "unknown"]];
    const AVPacketSideData *sd = sideData(p, AV_PKT_DATA_MASTERING_DISPLAY_METADATA);
    if (sd && sd->size >= sizeof(AVMasteringDisplayMetadata)) {
        const AVMasteringDisplayMetadata *m = (const void *)sd->data;
        if (m->has_luminance) [f addObject:[NSString stringWithFormat:@"mastering %.0f/%.4g nits", av_q2d(m->max_luminance), av_q2d(m->min_luminance)]];
    }
    sd = sideData(p, AV_PKT_DATA_CONTENT_LIGHT_LEVEL);
    if (sd && sd->size >= sizeof(AVContentLightMetadata)) {
        const AVContentLightMetadata *c = (const void *)sd->data;
        [f addObject:[NSString stringWithFormat:@"MaxCLL %u, MaxFALL %u", c->MaxCLL, c->MaxFALL]];
    }
    sd = sideData(p, AV_PKT_DATA_DOVI_CONF);
    if (sd && sd->size >= sizeof(AVDOVIDecoderConfigurationRecord)) {
        const AVDOVIDecoderConfigurationRecord *d = (const void *)sd->data;
        static const char *const compat[] = { "no fallback", "HDR10 fallback", "SDR fallback", "?", "HLG fallback", "?", "Blu-ray HDR10 fallback" };
        uint8_t c = d->dv_bl_signal_compatibility_id;
        [f addObject:[NSString stringWithFormat:@"Dolby Vision profile %u.%u, level %u, %s%s", d->dv_profile, c, d->dv_level,
                      c < 7 ? compat[c] : "?", d->el_present_flag ? ", enhancement layer" : ""]];
    }
    return f.count ? [f componentsJoinedByString:@", "] : nil;
}

static NSString *hms(double s) {
    long t = lround(s);
    return [NSString stringWithFormat:@"%ld:%02ld:%02ld", t / 3600, t / 60 % 60, t % 60];
}

- (NSString *)describeStream:(unsigned)i {
    AVStream *st = _fmt->streams[i];
    AVCodecParameters *p = st->codecpar;
    NSMutableArray *f = [NSMutableArray array];
    const char *prof = avcodec_profile_name(p->codec_id, p->profile);
    [f addObject:[NSString stringWithFormat:@"%s%s%s", avcodec_get_name(p->codec_id), prof ? " " : "", prof ?: ""]];
    if (p->codec_type == AVMEDIA_TYPE_VIDEO) {
        if (p->width > 0) [f addObject:[NSString stringWithFormat:@"%dx%d", p->width, p->height]];
        AVRational fr = st->avg_frame_rate.num ? st->avg_frame_rate : st->r_frame_rate;
        if (fr.num > 0 && fr.den > 0) [f addObject:[NSString stringWithFormat:@"%.3g fps", av_q2d(fr)]];
        const char *pix = av_get_pix_fmt_name(p->format);
        if (pix) [f addObject:@(pix)];
        if (p->color_trc == AVCOL_TRC_SMPTE2084) [f addObject:@"HDR10 (PQ)"];
        else if (p->color_trc == AVCOL_TRC_ARIB_STD_B67) [f addObject:@"HLG"];
        if (sideData(p, AV_PKT_DATA_DOVI_CONF)) [f addObject:@"Dolby Vision"];
    } else if (p->codec_type == AVMEDIA_TYPE_AUDIO) {
        char lay[64] = "";
        av_channel_layout_describe(&p->ch_layout, lay, sizeof lay);
        [f addObject:[NSString stringWithFormat:@"%d ch (%s)", p->ch_layout.nb_channels, lay]];
        if (p->sample_rate) [f addObject:[NSString stringWithFormat:@"%.1f kHz", p->sample_rate / 1000.0]];
        if (p->bits_per_raw_sample > 0) [f addObject:[NSString stringWithFormat:@"%d-bit", p->bits_per_raw_sample]];
    }
    int64_t br = streamBitrate(st);
    if (br > 0) [f addObject:br >= 1000000 ? [NSString stringWithFormat:@"%.1f Mb/s", br / 1e6]
                                           : [NSString stringWithFormat:@"%lld kb/s", (long long)(br / 1000)]];
    const AVDictionaryEntry *nb = av_dict_get(st->metadata, "NUMBER_OF_BYTES", NULL, AV_DICT_IGNORE_SUFFIX);
    if (nb && strtoll(nb->value, NULL, 10) > 0) [f addObject:sizeString(strtoll(nb->value, NULL, 10))];
    if (st->disposition & AV_DISPOSITION_DEFAULT) [f addObject:@"default"];
    if (st->disposition & AV_DISPOSITION_FORCED) [f addObject:@"forced"];
    if (st->disposition & AV_DISPOSITION_HEARING_IMPAIRED) [f addObject:@"SDH"];
    if (st->disposition & AV_DISPOSITION_COMMENT) [f addObject:@"commentary"];
    if (st->disposition & AV_DISPOSITION_ATTACHED_PIC) [f addObject:@"cover art"];

    const char *type = av_get_media_type_string(p->codec_type) ?: "data";
    const AVDictionaryEntry *lang = av_dict_get(st->metadata, "language", NULL, 0);
    const AVDictionaryEntry *title = av_dict_get(st->metadata, "title", NULL, 0);
    if (p->codec_type == AVMEDIA_TYPE_ATTACHMENT) title = av_dict_get(st->metadata, "filename", NULL, 0);
    NSString *lg = lang && strcmp(lang->value, "und") ? tagString(lang->value) : @"";
    lg = [lg stringByPaddingToLength:MAX(lg.length, 3) withString:@" " startingAtIndex:0];
    NSString *line = [NSString stringWithFormat:@"%@ #%-2u %-9s %@  %@", (int)i == _v.st || (int)i == _a.st ? @"▶" : @" ",
                      i, type, lg, [f componentsJoinedByString:@", "]];
    if (title && title->value[0]) line = [line stringByAppendingFormat:@"  “%@”", tagString(title->value)];
    NSString *more = p->codec_type == AVMEDIA_TYPE_VIDEO && !(st->disposition & AV_DISPOSITION_ATTACHED_PIC) ? videoDetails(st) : nil;
    if (more) line = [line stringByAppendingFormat:@"\n%21s%@", "", more];
    return line;
}

// Title/artist/album tags, cover art and a short audio line, for the audio-only
// window and Now Playing. Matroska tag names are matched case-insensitively.
- (void)readTags {
    NSString *(^tag)(const char *) = ^NSString *(const char *k) {
        const AVDictionaryEntry *e = av_dict_get(self->_fmt->metadata, k, NULL, 0);
        return e && e->value[0] ? tagString(e->value) : nil;
    };
    _title = tag("title");
    _artist = tag("artist") ?: tag("album_artist");
    _album = tag("album");

    // Cover: an attached picture (FFmpeg turns Matroska image attachments into these),
    // else any image attachment; a picture named "cover…" wins.
    int bestScore = -1;
    for (unsigned i = 0; i < _fmt->nb_streams; i++) {
        AVStream *st = _fmt->streams[i];
        const AVDictionaryEntry *fn = av_dict_get(st->metadata, "filename", NULL, 0);
        const AVDictionaryEntry *mt = av_dict_get(st->metadata, "mimetype", NULL, 0);
        const uint8_t *d = NULL; int n = 0;
        if (st->disposition & AV_DISPOSITION_ATTACHED_PIC) { d = st->attached_pic.data; n = st->attached_pic.size; }
        else if (st->codecpar->codec_type == AVMEDIA_TYPE_ATTACHMENT && mt && !strncmp(mt->value, "image/", 6)) {
            d = st->codecpar->extradata; n = st->codecpar->extradata_size;
        }
        if (!d || n <= 0) continue;
        int score = fn && !strncasecmp(fn->value, "cover", 5) ? 1 : 0;
        if (score > bestScore) { bestScore = score; _coverArt = [NSData dataWithBytes:d length:(NSUInteger)n]; }
    }
    if (!_coverArt) [self readFolderCover];

    if (_a.st < 0) { _audioBrief = @"No playable audio"; return; }
    const AVCodecParameters *p = _fmt->streams[_a.st]->codecpar;
    char lay[64] = "";
    av_channel_layout_describe(&p->ch_layout, lay, sizeof lay);
    _audioBrief = _atmosPassthrough ? [NSString stringWithFormat:@"Dolby Atmos · E-AC-3 JOC, %s bed", lay]
                                    : [NSString stringWithFormat:@"%@ %s", codecBrief(p->codec_id), lay];
    if (_drp) _audioBrief = [NSString stringWithFormat:@"Dolby Atmos · TrueHD, rendered to 7.1.4 by the Dolby Reference Player"];
    else if (_transcode && isAtmosTrueHD(p))
        _audioBrief = [_audioBrief stringByAppendingString:@" · Atmos bed only"];
}

// Cover art from the file's folder, for files with none embedded: an image named
// after the file, else cover/folder/front/albumart. Names match case-insensitively
// (one directory listing, so it also works on case-sensitive NFS shares).
- (void)readFolderCover {
    NSString *dir = _path.stringByDeletingLastPathComponent;
    NSArray<NSString *> *names = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil];
    if (!names.count) return;
    NSString *stem = _path.lastPathComponent.stringByDeletingPathExtension.lowercaseString;
    NSArray<NSString *> *stems = @[stem, @"cover", @"folder", @"front", @"albumart"];
    NSArray<NSString *> *exts = @[@"jpg", @"jpeg", @"png"];
    NSString *best = nil; NSUInteger bestRank = NSNotFound;
    for (NSString *n in names) {
        NSString *lc = n.lowercaseString;
        if (![exts containsObject:lc.pathExtension]) continue;
        NSUInteger r = [stems indexOfObject:lc.stringByDeletingPathExtension];
        if (r < bestRank) { bestRank = r; best = n; }
    }
    if (!best) return;
    NSString *file = [dir stringByAppendingPathComponent:best];
    unsigned long long size = [[NSFileManager.defaultManager attributesOfItemAtPath:file error:nil] fileSize];
    if (size == 0 || size > 32u << 20) return;  // skip empty or implausibly large files
    NSData *d = [NSData dataWithContentsOfFile:file];
    if (!d) return;
    _coverArt = d;
    _coverFile = best;
}

- (NSString *)describeFile {
    NSMutableString *s = [NSMutableString string];
    if (_parts) {
        [s appendFormat:@"Album      %@\n", _album];
        [s appendFormat:@"Folder     %@\n", _folder];
        [s appendFormat:@"Duration   %@\n", hms(_duration)];
        if (_coverFile) [s appendFormat:@"Cover      %@ (from folder)\n", _coverFile];
        [s appendFormat:@"\nPlaying\n  Audio    %@\n  Served   as one HLS stream, %lu segments of about %.0f s\n",
                         _audioSummary, (unsigned long)_nseg, kTargetSegmentSeconds];
        [s appendFormat:@"\nTracks (%lu)\n", (unsigned long)_parts.count];
        int n = 0;
        for (AlbumPart *p in _parts) [s appendFormat:@"  %2d  %@  %@  (%@)\n", ++n, hms(p->first / (double)_outRate), p->title, p->path.lastPathComponent];
        return s;
    }
    [s appendFormat:@"File       %@\n", _path.lastPathComponent];
    [s appendFormat:@"Folder     %@\n", [NSURL fileURLWithPath:_path].URLByDeletingLastPathComponent.path];
    unsigned long long size = [[NSFileManager.defaultManager attributesOfItemAtPath:_path error:nil] fileSize];
    if (size) [s appendFormat:@"Size       %@\n", sizeString((long long)size)];
    [s appendFormat:@"Container  %s\n", _fmt->iformat->long_name ?: _fmt->iformat->name];
    [s appendFormat:@"Duration   %@\n", hms(_duration)];
    if (_fmt->bit_rate > 0) [s appendFormat:@"Bitrate    %.1f Mb/s overall\n", _fmt->bit_rate / 1e6];
    const AVDictionaryEntry *title = av_dict_get(_fmt->metadata, "title", NULL, 0);
    if (title && title->value[0]) [s appendFormat:@"Title      %@\n", tagString(title->value)];
    const AVDictionaryEntry *enc = av_dict_get(_fmt->metadata, "encoder", NULL, 0);
    if (enc && enc->value[0]) [s appendFormat:@"Written by %@\n", tagString(enc->value)];
    if (_coverFile) [s appendFormat:@"Cover      %@ (from folder)\n", _coverFile];
    const AVDictionaryEntry *ct = av_dict_get(_fmt->metadata, "creation_time", NULL, 0);
    if (ct && ct->value[0]) {
        NSString *t = [tagString(ct->value) stringByReplacingOccurrencesOfString:@"T" withString:@" "];
        [s appendFormat:@"Created    %@\n", [t substringToIndex:MIN(t.length, 19)]];
    }

    [s appendString:@"\nPlaying\n"];
    [s appendFormat:@"  Video    %@\n", _videoSummary ?: @"none"];
    [s appendFormat:@"  Audio    %@\n", _audioSummary];
    [s appendFormat:@"  Served   as HLS, %lu segments of about %.0f s\n", (unsigned long)_nseg, kTargetSegmentSeconds];

    [s appendString:@"\nStreams (▶ = playing)\n"];
    for (unsigned i = 0; i < _fmt->nb_streams; i++) [s appendFormat:@"%@\n", [self describeStream:i]];

    if (_fmt->nb_chapters) [s appendFormat:@"\nChapters (%u)\n", _fmt->nb_chapters];
    for (unsigned i = 0; i < _fmt->nb_chapters; i++) {
        const AVChapter *c = _fmt->chapters[i];
        const AVDictionaryEntry *ctitle = av_dict_get(c->metadata, "title", NULL, 0);
        [s appendFormat:@"  %2u  %@  %@\n", i + 1, hms(c->start * av_q2d(c->time_base)), ctitle ? tagString(ctitle->value) : @""];
    }
    return s;
}

// Segment boundaries: group the container's keyframe index (Matroska Cues)
// into ~6 s segments.  Without an index, use a fixed grid; each segment then
// starts at the first keyframe at/after its grid time (same rule on both
// sides of every boundary, so segments always tile exactly).
- (void)buildSegments {
    int64_t start = _parts || _fmt->start_time == AV_NOPTS_VALUE ? 0 : _fmt->start_time;
    int64_t end = start + (_parts ? av_rescale(_albumSamples, AV_TIME_BASE, _outRate) : _fmt->duration);
    int64_t target = (int64_t)(kTargetSegmentSeconds * AV_TIME_BASE);
    NSMutableArray<NSNumber *> *b = [NSMutableArray array];

    if (_idxSt >= 0 && !_parts) {
        AVStream *st = _fmt->streams[_idxSt];
        // Matroska loads Cues lazily, on the first seek.
        av_seek_frame(_fmt, _idxSt, av_rescale_q(start + _fmt->duration / 2, AV_TIME_BASE_Q, st->time_base), AVSEEK_FLAG_BACKWARD);
        int n = avformat_index_get_entries_count(st);
        int64_t *kf = malloc(sizeof(int64_t) * (n + 1)); int nk = 0;
        for (int i = 0; i < n; i++) {
            const AVIndexEntry *e = avformat_index_get_entry(st, i);
            if (e->flags & AVINDEX_KEYFRAME) kf[nk++] = av_rescale_q(e->timestamp, st->time_base, AV_TIME_BASE_Q);
        }
        qsort(kf, nk, sizeof(int64_t), cmp_i64);
        if (nk > 1 && (double)(end - start) / nk < 30.0 * AV_TIME_BASE) {   // a usable index
            int64_t last = INT64_MIN;
            for (int i = 0; i < nk; i++) {
                if (kf[i] >= end) break;
                if (last == INT64_MIN || kf[i] - last >= target) { [b addObject:@(kf[i])]; last = kf[i]; }
            }
        }
        free(kf);
    }
    if (b.count == 0) for (int64_t t = start; t < end; t += target) [b addObject:@(t)];
    // Avoid a tiny trailing segment.
    if (b.count > 1 && end - b.lastObject.longLongValue < target / 3) [b removeLastObject];

    _nseg = b.count;
    _starts = malloc(sizeof(int64_t) * (_nseg + 1));
    for (NSUInteger i = 0; i < _nseg; i++) _starts[i] = b[i].longLongValue;
    _starts[_nseg] = INT64_MAX;

    NSMutableString *m = [NSMutableString string];
    double maxDur = 0;
    for (NSUInteger i = 0; i < _nseg; i++) {
        int64_t s0 = i == 0 ? start : _starts[i];
        int64_t s1 = i + 1 < _nseg ? _starts[i + 1] : end;
        double d = (s1 - s0) / (double)AV_TIME_BASE;
        maxDur = MAX(maxDur, d);
        [m appendFormat:@"#EXTINF:%.6f,\nseg%lu.m4s\n", d, (unsigned long)i];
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

- (void)prepareLeadingSilence {
    if (_a.st < 0 || _transcode) return;
    AVCodecParameters *p = _fmt->streams[_a.st]->codecpar;
    if (p->codec_id != AV_CODEC_ID_EAC3 && p->codec_id != AV_CODEC_ID_AC3) return;
    // First audio and first video timestamps.  Each stream is read on its own:
    // files that aren't interleaved by time (many MP4s store long runs of one
    // track) would otherwise report a far-too-late first audio packet.
    int64_t firstA = [self firstTimeOfStream:_a.st];
    int64_t firstV = _v.st >= 0 ? [self firstTimeOfStream:_v.st] : AV_NOPTS_VALUE;
    int64_t firstVus = firstV != AV_NOPTS_VALUE ? av_rescale_q(firstV, _v.tb, AV_TIME_BASE_Q) : INT64_MAX;
    if (firstA == AV_NOPTS_VALUE) return;
    int64_t startUs = firstVus != INT64_MAX ? firstVus : (_fmt->start_time != AV_NOPTS_VALUE ? _fmt->start_time : 0);
    if (av_rescale_q(firstA, _a.tb, AV_TIME_BASE_Q) - startUs < 50000) return;   // no meaningful gap

    // Encode one silent frame with FFmpeg's (E-)AC-3 encoder.
    const AVCodec *ec = avcodec_find_encoder(p->codec_id);
    AVCodecContext *e = ec ? avcodec_alloc_context3(ec) : NULL;
    if (!e) return;
    e->sample_rate = p->sample_rate;
    e->sample_fmt = AV_SAMPLE_FMT_FLTP;
    e->bit_rate = 192000;
    e->ch_layout = (AVChannelLayout)AV_CHANNEL_LAYOUT_5POINT1;
    e->time_base = (AVRational){1, p->sample_rate};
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
        _silenceDur = av_rescale_q(e->frame_size, (AVRational){1, p->sample_rate}, _a.tb);
    }
    avcodec_free_context(&e);
    if (!_silence || _silenceDur <= 0) { if (_silence) av_packet_free(&_silence); return; }
    _firstAudioPts = firstA;
    // Filler frames run back from the first real frame, so they join it seamlessly.
    _audioSummary = [_audioSummary stringByAppendingFormat:@" (silence added before audio starts at %.2f s)", firstA * av_q2d(_a.tb)];
}

- (NSUInteger)segmentCount { return _nseg; }
- (BOOL)drpRendering { return _drp; }
- (double)preferredForwardBuffer { return _drp ? 15 : 0; }
- (NSString *)playlist { return _playlist; }
- (NSData *)initializationSegment { return _init; }

static int64_t pktTime(const AVPacket *p) { return p->pts != AV_NOPTS_VALUE ? p->pts : p->dts; }

// --- Fast seeking in WavPack ----------------------------------------------------
// FFmpeg has no index for .wv files and reaches a new position by reading everything
// before it (many seconds for a whole album on a network share).  Every WavPack block
// header holds its sample position, so find the block near the target by bisection and
// give it to FFmpeg as an index entry; its normal seek then starts there.
typedef struct { int64_t pos, sample; } WvBlock;

static BOOL wvHeader(const uint8_t *h, uint32_t *next) {
    uint32_t size = AV_RL32(h + 4), version = AV_RL16(h + 8);
    *next = size + 8;
    return !memcmp(h, "wvpk", 4) && version >= 0x402 && version <= 0x410 && size >= 24 && size < 1 << 20;
}

// First block at or after `from` that starts a frame (multichannel frames are several blocks).
static BOOL wvFrameAfter(int fd, int64_t from, uint8_t *buf, size_t cap, WvBlock *b) {
    ssize_t n = pread(fd, buf, cap, from);
    for (ssize_t i = 0; i + 32 <= n; i++) {
        uint32_t next, next2;
        if (buf[i] != 'w' || !wvHeader(buf + i, &next)) continue;
        if (i + next + 32 > n || !wvHeader(buf + i + next, &next2)) continue;   // chance match, or cut off
        uint32_t samples = AV_RL32(buf + i + 20), flags = AV_RL32(buf + i + 24);
        if (!samples || !(flags & 0x800)) continue;
        b->pos = from + i;
        b->sample = AV_RL32(buf + i + 16) | (int64_t)buf[i + 10] << 32;
        return YES;
    }
    return NO;
}

- (void)indexWavPackNear:(int64_t)ts {
    AVStream *st = _fmt->streams[_a.st];
    if (strcmp(_fmt->iformat->name, "wv") || ts <= 0 || av_cmp_q(st->time_base, (AVRational){1, st->codecpar->sample_rate})) return;
    const int64_t nearby = 2 * (int64_t)st->codecpar->sample_rate;
    int e = av_index_search_timestamp(st, ts, AVSEEK_FLAG_BACKWARD);
    if (e >= 0 && avformat_index_get_entry(st, e)->timestamp >= ts - nearby) return;   // e.g. playing on
    int fd = open(_path.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) return;
    const size_t cap = 2 << 20;
    uint8_t *buf = malloc(cap);
    struct stat sb;
    WvBlock lo = {0, 0}, b = {0, 0};
    int64_t hi = fstat(fd, &sb) ? 0 : sb.st_size;
    double hiSample = st->duration > 0 ? st->duration : 0;
    for (int k = 0; buf && k < 24 && hiSample > lo.sample && hi - lo.pos > (int64_t)cap / 2 && ts - lo.sample > nearby; k++) {
        // Bit rates are fairly even: interpolate, aiming a little early; bisect if that stalls.
        double f = k < 8 ? (ts - nearby / 2 - lo.sample) / (hiSample - lo.sample) : 0.5;
        int64_t at = lo.pos + (int64_t)((hi - lo.pos) * MIN(MAX(f, 0.02), 0.98));
        if (!wvFrameAfter(fd, at, buf, cap, &b) || b.sample > ts || b.pos >= hi) {
            if (at >= hi) break;
            hi = at;
            if (b.sample > ts && b.sample < hiSample) hiSample = b.sample;
        } else if (b.sample <= lo.sample) break;
        else lo = b;
    }
    if (lo.sample > 0) av_add_index_entry(st, lo.pos, lo.sample, 0, 0, AVINDEX_KEYFRAME);
    free(buf);
    close(fd);
}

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

// Read the packets belonging to segment k.  Video: from the first keyframe
// with pts >= start(k) up to (excluding) the first keyframe with
// pts >= start(k+1).  Audio: packets with pts in [start(k), start(k+1)).
// *vNext / *aNext receive the pts of the first packet of the next segment
// (AV_NOPTS_VALUE at end of file), used for the last sample's duration.
- (void)collect:(NSUInteger)k video:(PktList *)vl audio:(PktList *)al vNext:(int64_t *)vNext aNext:(int64_t *)aNext {
    [self collect:k video:vl audio:al vNext:vNext aNext:aNext eof:NULL];
}

- (void)collect:(NSUInteger)k video:(PktList *)vl audio:(PktList *)al vNext:(int64_t *)vNext aNext:(int64_t *)aNext eof:(BOOL *)eof {
    if (_parts) { if (eof) *eof = NO; *vNext = *aNext = AV_NOPTS_VALUE; return; }   // read by albumPCMFrom:
    int64_t s0 = _starts[k], s1 = _starts[k + 1];
    // Transcoded audio is trimmed sample-accurately after decoding, so collect
    // packets with decoder pre-roll before s0 and a margin past s1.
    int64_t a0 = _transcode ? s0 - 1000000 : s0;
    int64_t a1 = _transcode && s1 != INT64_MAX ? s1 + 200000 : s1;
    if (eof) *eof = NO;
    *vNext = *aNext = AV_NOPTS_VALUE;
    int seekSt = _idxSt >= 0 ? _idxSt : _a.st;
    if (_a.st >= 0 && [self isPastVideoIndex:s0 - kSeekMarginUs]) seekSt = _a.st;
    AVRational stb = _fmt->streams[seekSt]->time_base;
    int64_t ts = av_rescale_q(s0 - kSeekMarginUs, AV_TIME_BASE_Q, stb);
    // A just-opened file is already at its start (and a one-frame FLAC can't seek back to it).
    BOOL skipSeek = _atStart && s0 == 0;
    _atStart = NO;
    if (!skipSeek) [self indexWavPackNear:ts];
    if (!skipSeek && avformat_seek_file(_fmt, seekSt, INT64_MIN, ts, ts, 0) < 0)
        avformat_seek_file(_fmt, seekSt, INT64_MIN, INT64_MIN, INT64_MIN, 0);

    int vState = _v.st >= 0 ? 0 : 2;   // 0 waiting for keyframe, 1 collecting, 2 done
    int vExtra = 0;
    BOOL tagNext = NO;   // the next pushed video packet starts the following segment
    BOOL aDone = _a.st < 0;
    BOOL aIn = NO;   // the last timestamped audio packet fell inside the window
    AVPacket *pk = av_packet_alloc();
    for (;;) {
        if (vState == 2 && aDone) break;
        if (av_read_frame(_fmt, pk) < 0) { if (eof) *eof = YES; break; }
        int64_t t = pktTime(pk);
        if (t == AV_NOPTS_VALUE) {
            // Laced Matroska frames (mkvmerge TrueHD: ~20 access units per block) carry
            // a timestamp on the first frame only.  Decoded audio needs every frame, and
            // takes its timing from the decoder, so keep the rest of a lace that started
            // inside the window.
            if (pk->stream_index == _a.st && !aDone && aIn && _transcode) pl_push(al, av_packet_clone(pk));
            av_packet_unref(pk);
            continue;
        }
        if (pk->stream_index == _v.st && vState != 2) {
            int64_t us = av_rescale_q(t, _v.tb, AV_TIME_BASE_Q);
            BOOL key = [self isRandomAccess:pk];
            if (vState == 0 && key && us >= s0) vState = 1;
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
        } else if (pk->stream_index == _a.st && !aDone) {
            int64_t us = av_rescale_q(t, _a.tb, AV_TIME_BASE_Q);
            aIn = us >= a0 && us < a1;
            if (us >= a1) { *aNext = t; aDone = YES; }
            else if (us >= a0) pl_push(al, av_packet_clone(pk));
        }
        av_packet_unref(pk);
    }
    av_packet_free(&pk);
    if (_silence) {   // prepend filler frames that fall in this segment's audio window
        PktList syn = {0};
        int64_t startTb = av_rescale_q(_starts[0], AV_TIME_BASE_Q, _a.tb);
        int64_t n = (_firstAudioPts - startTb + _silenceDur - 1) / _silenceDur;
        for (int64_t j = n; j >= 1; j--) {
            int64_t pts = _firstAudioPts - j * _silenceDur;
            int64_t us = av_rescale_q(pts, _a.tb, AV_TIME_BASE_Q);
            if (us < a0 || us >= a1) continue;
            AVPacket *q = av_packet_clone(_silence);
            q->pts = q->dts = pts; q->duration = _silenceDur; q->stream_index = _a.st; q->opaque = kSynthetic;
            pl_push(&syn, q);
        }
        if (syn.n) {
            for (int i = 0; i < al->n; i++) pl_push(&syn, al->p[i]);
            free(al->p);
            *al = syn;
        }
    }
}

// --- Transcode fallback ----------------------------------------------------
- (NSString *)setupTranscode {
    AVCodecParameters *p = _fmt->streams[_a.st]->codecpar;
    const AVCodec *dc = avcodec_find_decoder(p->codec_id);
    if (!dc) return @"No decoder for the audio track.";
    if (_dec) avcodec_free_context(&_dec);
    _dec = avcodec_alloc_context3(dc);
    avcodec_parameters_to_context(_dec, p);
    _dec->pkt_timebase = _a.tb;
    if (avcodec_open2(_dec, dc, NULL) < 0) return @"Could not open the audio decoder.";
    _outRate = p->sample_rate;
    av_channel_layout_uninit(&_outLayout);
    // Stereo/mono stay as they are; anything else becomes 5.1 (7.1 rears folded
    // into the side surrounds).  ALAC's 8-channel layout is "7.1 wide" (front
    // Lc/Rc), so true 7.1 cannot be carried.  The DRP path outputs 7.1.4.
    // So does a source labeled 7.1.4, channel for channel.
    const AVChannelLayout l714 = AV_CHANNEL_LAYOUT_7POINT1POINT4_BACK;
    _pcm714 = _drp || av_channel_layout_compare(&p->ch_layout, &l714) == 0;
    if (_pcm714) _outLayout = l714;
    else if (p->ch_layout.nb_channels <= 2) av_channel_layout_default(&_outLayout, p->ch_layout.nb_channels);
    else _outLayout = (AVChannelLayout)AV_CHANNEL_LAYOUT_5POINT1_BACK;
    return nil;
}

// --- Album: a folder of tracks -------------------------------------------------
static NSString *dictTag(const AVFormatContext *f, const char *k) {
    const AVDictionaryEntry *e = av_dict_get(f->metadata, k, NULL, 0);
    return e && e->value[0] ? tagString(e->value) : nil;
}

static AlbumPart *probePart(NSString *path) {
    AVFormatContext *f = NULL;
    if (avformat_open_input(&f, path.fileSystemRepresentation, NULL, NULL) < 0) return nil;
    AlbumPart *p = nil;
    int a = avformat_find_stream_info(f, NULL) < 0 ? -1 : av_find_best_stream(f, AVMEDIA_TYPE_AUDIO, -1, -1, NULL, 0);
    if (a >= 0) {
        AVStream *st = f->streams[a];
        p = [AlbumPart new];
        p->path = path;
        p->codec = st->codecpar->codec_id;
        p->rate = st->codecpar->sample_rate;
        av_channel_layout_copy(&p->layout, &st->codecpar->ch_layout);
        // The length must be known to the sample, or later tracks would be misplaced.
        BOOL exact = p->rate > 0 && av_cmp_q(st->time_base, (AVRational){1, p->rate}) == 0;
        p->count = exact && st->duration != AV_NOPTS_VALUE ? st->duration : 0;
        p->title = dictTag(f, "title"); p->artist = dictTag(f, "artist");
        p->album = dictTag(f, "album"); p->albumArtist = dictTag(f, "album_artist");
        p->track = dictTag(f, "track").intValue; p->disc = dictTag(f, "disc").intValue;   // "1/21" -> 1
        if (!p->title) {   // "03 - Name" / "1-03 Name" -> "Name"
            NSString *n = path.lastPathComponent.stringByDeletingPathExtension;
            NSRange r = [n rangeOfString:@"^\\d{1,3}(-\\d{1,3})?([\\s._]+-?|-)\\s*(?=\\S)" options:NSRegularExpressionSearch];
            p->title = r.location == NSNotFound ? n : [n substringFromIndex:NSMaxRange(r)];
        }
    }
    avformat_close_input(&f);
    return p;
}

// _path is a folder: find its tracks. One track: play it as a plain file. Several: set up
// _parts. A folder may hold an album twice (e.g. one .wv plus WAVs cut from it), so only one
// file type is used: the one with most files. Returns an error message or nil.
- (NSString *)findAlbum {
    _folder = _path;
    NSMutableArray<NSString *> *names = nil;
    NSArray *all = [NSFileManager.defaultManager contentsOfDirectoryAtPath:_folder error:nil];
    for (NSString *ext in @[@"wv", @"flac", @"wav"]) {
        NSMutableArray *m = [NSMutableArray array];
        for (NSString *n in all) if (![n hasPrefix:@"."] && [n.pathExtension.lowercaseString isEqualToString:ext]) [m addObject:n];
        if (m.count > names.count) names = m;
    }
    if (!names.count) return @"This folder has no WavPack, FLAC or WAV files. (Subfolders aren't searched.)";
    if (names.count > 999) return @"This folder has too many files to play as an album.";
    [names sortUsingSelector:@selector(localizedStandardCompare:)];
    if (names.count == 1) { _path = [_folder stringByAppendingPathComponent:names[0]]; return nil; }

    NSMutableArray<AlbumPart *> *parts = [NSMutableArray array];
    NSMutableSet *slots = [NSMutableSet set];
    for (NSString *n in names) {
        AlbumPart *p = probePart([_folder stringByAppendingPathComponent:n]);
        if (!p) return [NSString stringWithFormat:@"“%@” could not be read.", n];
        if (p->count <= 0) return [NSString stringWithFormat:@"The exact length of “%@” is unknown, so the folder can't be played as an album.", n];
        AlbumPart *f = parts.firstObject;
        if (f && (p->rate != f->rate || av_channel_layout_compare(&p->layout, &f->layout) != 0)) {
            char a[64] = "", b[64] = "";
            av_channel_layout_describe(&f->layout, a, sizeof a); av_channel_layout_describe(&p->layout, b, sizeof b);
            return [NSString stringWithFormat:@"The tracks have different formats, so they can't be played as one album: “%@” is %s, %.4g kHz, but “%@” is %s, %.4g kHz.",
                    f->path.lastPathComponent, a, f->rate / 1000.0, n, b, p->rate / 1000.0];
        }
        if (p->track > 0) [slots addObject:@(p->disc * 10000 + p->track)];
        [parts addObject:p];
    }
    // Disc and track tags decide the order if every file has a place of its own, else file names.
    if (slots.count == parts.count)
        [parts sortUsingComparator:^NSComparisonResult(AlbumPart *a, AlbumPart *b) {
            return [@(a->disc * 10000 + a->track) compare:@(b->disc * 10000 + b->track)];
        }];
    for (AlbumPart *p in parts) { p->first = _albumSamples; _albumSamples += p->count; }
    _parts = parts;
    _partReaders = [NSMutableDictionary dictionary];
    _path = parts[0]->path;
    return nil;
}

- (BOOL)isAlbum { return _parts != nil; }
- (NSString *)mediaPath { return _path; }

// Reader for one part: a Segmenter with just the demuxer and decoder set up.
- (nullable Segmenter *)readerForPart:(NSUInteger)i {
    Segmenter *s = _partReaders[@(i)];
    if (s) return s;
    for (NSNumber *k in _partReaders.allKeys)   // keep the neighbors only
        if (k.unsignedIntegerValue + 1 < i || k.unsignedIntegerValue > i + 1) [_partReaders removeObjectForKey:k];
    s = [[Segmenter alloc] init];
    s->_path = _parts[i]->path;
    s->_v.st = s->_a.st = s->_idxSt = -1;
    if (avformat_open_input(&s->_fmt, s->_path.fileSystemRepresentation, NULL, NULL) < 0 || avformat_find_stream_info(s->_fmt, NULL) < 0) return nil;
    s->_a.st = av_find_best_stream(s->_fmt, AVMEDIA_TYPE_AUDIO, -1, -1, NULL, 0);
    if (s->_a.st < 0) return nil;
    s->_a.tb = s->_fmt->streams[s->_a.st]->time_base;
    s->_transcode = YES;
    s->_atStart = YES;
    // The file may have been replaced since the folder was read.
    if ([s setupTranscode] || s->_outRate != _outRate || av_channel_layout_compare(&s->_outLayout, &_outLayout) != 0) return nil;
    s->_nseg = 1;
    s->_starts = calloc(2, sizeof(int64_t));
    _partReaders[@(i)] = s;
    return s;
}

// Samples [n0, n1) of the album. Always the full count: whatever a part fails to deliver is
// silent, so the tracks after it stay in place.
- (int32_t **)albumPCMFrom:(int64_t)n0 to:(int64_t)n1 count:(size_t *)count {
    const int nch = _outLayout.nb_channels;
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
            if (try) [_partReaders removeObjectForKey:@(i)];
            Segmenter *r = [self readerForPart:i];
            if (!r) continue;
            int64_t la = a - p->first, lb = b - p->first, vn, an; BOOL eof = NO;
            r->_starts[0] = av_rescale_rnd(la, AV_TIME_BASE, _outRate, AV_ROUND_DOWN);
            r->_starts[1] = lb >= p->count ? INT64_MAX : av_rescale_rnd(lb, AV_TIME_BASE, _outRate, AV_ROUND_UP);
            PktList v = {0}, raw = {0};
            [r collect:0 video:&v audio:&raw vNext:&vn aNext:&an eof:&eof];
            int32_t **x = [r decode:&raw eof:eof from:la to:lb count:&got];
            for (int c = 0; x && c < nch; c++) if (got) memcpy(pcm[c] + (a - n0), x[c], got * sizeof(int32_t));
            freePCM(x, nch);
            pl_free(&raw); pl_free(&v);
        }
        if ((int64_t)got < b - a) {
            _standIn = YES;
            NSLog(@"PlayAtmos: %@: %lld samples missing, played as silence", p->path.lastPathComponent, b - a - (int64_t)got);
        }
    }
    *count = (size_t)(n1 - n0);
    return pcm;
}

- (void)describeTranscode {
    AVCodecParameters *p = _fmt->streams[_a.st]->codecpar;
    const char *prof = avcodec_profile_name(p->codec_id, p->profile);
    if (_drp) {
        _audioSummary = [NSString stringWithFormat:@"%s%s%s %d ch bed → 7.1.4 PCM (Atmos objects rendered by the Dolby Reference Player, "
                                                    "decoding from the start; after a jump ahead the 7.1 bed plays until it catches up)",
                         avcodec_get_name(p->codec_id), prof ? " " : "", prof ? prof : "", p->ch_layout.nb_channels];
        return;
    }
    if (_pcm714) {
        _audioSummary = [NSString stringWithFormat:@"%s%s%s 7.1.4 → 24-bit PCM, all 12 channels", avcodec_get_name(p->codec_id),
                         prof ? " " : "", prof ? prof : ""];
        return;
    }
    _audioSummary = [NSString stringWithFormat:@"%s%s%s %d ch → ALAC %d ch (lossless re-encode)", avcodec_get_name(p->codec_id),
                     prof ? " " : "", prof ? prof : "", p->ch_layout.nb_channels, _outLayout.nb_channels];
    // Non-ASCII text must go through NSString, not %s (which assumes MacRoman).
    if (isAtmosTrueHD(p)) _audioSummary = [_audioSummary stringByAppendingString:@" — TrueHD Atmos objects NOT rendered, bed only"];
}

// Explicit downmix matrix (out x in) for the fallback path.  Same-named channels
// pass through at unity (no normalisation, no LFE bleed, unlike swr's default);
// side + rear surrounds fold into the 5.1 surrounds at -3 dB each; a 6.1 back
// centre feeds both surrounds at -3 dB; front-wide channels fold into L/R.
// Outputs with both side and rear surrounds (the 7.1.4 bed stand-in) take each
// directly, and a back centre feeds the rears at -3 dB.
static void buildMatrix(const AVChannelLayout *in, const AVChannelLayout *out, double *m) {
    const double h = M_SQRT1_2;
    int ni = in->nb_channels, no = out->nb_channels;
    for (int o = 0; o < no; o++) {
        enum AVChannel oc = av_channel_layout_channel_from_index(out, o);
        double *row = m + o * ni;
        for (int i = 0; i < ni; i++) row[i] = 0;
        // Direct match first.
        int di = av_channel_layout_index_from_channel(in, oc);
        // Surround output: gather side/rear inputs.
        BOOL outHasSides = av_channel_layout_index_from_channel(out, AV_CHAN_SIDE_LEFT) >= 0;
        if ((oc == AV_CHAN_BACK_LEFT || oc == AV_CHAN_BACK_RIGHT) && !outHasSides) {
            BOOL left = oc == AV_CHAN_BACK_LEFT;
            int side = av_channel_layout_index_from_channel(in, left ? AV_CHAN_SIDE_LEFT : AV_CHAN_SIDE_RIGHT);
            int back = av_channel_layout_index_from_channel(in, left ? AV_CHAN_BACK_LEFT : AV_CHAN_BACK_RIGHT);
            int bc = av_channel_layout_index_from_channel(in, AV_CHAN_BACK_CENTER);
            if (side >= 0 && back >= 0) { row[side] = h; row[back] = h; }
            else if (side >= 0) row[side] = 1;
            else if (back >= 0) row[back] = 1;
            if (bc >= 0) row[bc] = h;
            continue;
        }
        if (di >= 0) row[di] = 1;
        if (oc == AV_CHAN_BACK_LEFT || oc == AV_CHAN_BACK_RIGHT) {
            int bc = av_channel_layout_index_from_channel(in, AV_CHAN_BACK_CENTER);
            if (bc >= 0) row[bc] = h;
        }
        if (oc == AV_CHAN_FRONT_LEFT || oc == AV_CHAN_FRONT_RIGHT) {
            int wide = av_channel_layout_index_from_channel(in, oc == AV_CHAN_FRONT_LEFT ? AV_CHAN_FRONT_LEFT_OF_CENTER : AV_CHAN_FRONT_RIGHT_OF_CENTER);
            if (wide >= 0) row[wide] = h;
        }
        // Mono source to stereo/5.1 output: centre-only input feeds front centre (or L+R).
        if (ni == 1 && no == 2) row[0] = h;
    }
}

static void freePCM(int32_t **pcm, int nch);

- (AVCodecContext *)newEncoder {
    // 7.1.4 PCM: the "encoder" only supplies codec parameters for the init segment
    // (24-bit PCM -> 'ipcm' with a 'chnl' layout); segments are written directly.
    const AVCodec *ec = avcodec_find_encoder(_pcm714 ? AV_CODEC_ID_PCM_S24LE : AV_CODEC_ID_ALAC);
    AVCodecContext *e = avcodec_alloc_context3(ec);
    e->sample_rate = _outRate;
    e->sample_fmt = _pcm714 ? AV_SAMPLE_FMT_S32 : AV_SAMPLE_FMT_S32P;
    e->bits_per_raw_sample = 24;
    av_channel_layout_copy(&e->ch_layout, &_outLayout);
    e->time_base = (AVRational){1, _outRate};
    if (avcodec_open2(e, ec, NULL) < 0) avcodec_free_context(&e);
    return e;
}

// Sample position (1/sr) of every packet of a TrueHD/MLP list, or NULL for other
// codecs.  Each packet is one access unit (AU), on a grid anchored at the stream
// start.  Only the first AU of a Matroska lace has a timestamp, and it is rounded
// to 1 ms, which is more than half an AU (0.83 ms at 48 kHz): rounding each one to
// the grid picks a neighbouring AU now and then, so segments would disagree.
// Instead AUs are counted from the first timestamped one, and the AU index of
// that one is fitted to all lace timestamps of the run (mean of the residuals,
// ~60 laces per segment), which is exact.  A timestamp more than 2 AUs off the
// fit is a real discontinuity and starts a new run.  Caller frees.
- (int64_t *)accessUnitPositions:(PktList *)raw rate:(int64_t)sr {
    AVCodecParameters *cp = _fmt->streams[_a.st]->codecpar;
    if (cp->codec_id != AV_CODEC_ID_TRUEHD && cp->codec_id != AV_CODEC_ID_MLP) return NULL;
    int au = cp->frame_size > 0 ? cp->frame_size : 40;
    int64_t st0 = _fmt->streams[_a.st]->start_time;
    if (st0 == AV_NOPTS_VALUE) st0 = 0;
    AVRational str = (AVRational){1, (int)sr};
    int64_t base = av_rescale_q(st0, _a.tb, str);
    int64_t *pos = malloc(sizeof(int64_t) * (raw->n + 1));
    for (int i = 0; i < raw->n; i++) pos[i] = AV_NOPTS_VALUE;
    int i = 0;
    while (i < raw->n) {
        while (i < raw->n && pktTime(raw->p[i]) == AV_NOPTS_VALUE) i++;   // run starts at a timestamp
        if (i >= raw->n) break;
        int start = i, end = i;
        double sum = 0; int nts = 0;   // residuals: timestamp in AUs minus AU count within the run
        for (int j = i, c = 0; j < raw->n; j++, c++) {
            int64_t t = pktTime(raw->p[j]);
            if (t != AV_NOPTS_VALUE) {
                double r = av_rescale_q(t - st0, _a.tb, str) / (double)au - c;
                if (nts && fabs(r - sum / nts) > 2) break;   // discontinuity: next run
                sum += r; nts++;
            }
            end = j + 1;
        }
        int64_t n0 = llround(sum / nts);
        for (int j = start; j < end; j++) pos[j] = base + (n0 + (j - start)) * au;
        i = end;
    }
    return pos;
}

// Decode `raw` and keep exactly the samples [ceil(s0*sr), ceil(s1*sr)) of segment k,
// then encode them to ALAC.  Output packets get pts in samples (1/sr).
- (void)transcodeSegment:(NSUInteger)k raw:(PktList *)raw eof:(BOOL)eof out:(PktList *)out firstSample:(int64_t *)firstSample {
    const int64_t sr = _outRate;
    int64_t n0 = av_rescale_rnd(_starts[k], sr, AV_TIME_BASE, AV_ROUND_UP);
    int64_t n1 = k + 1 < _nseg ? av_rescale_rnd(_starts[k + 1], sr, AV_TIME_BASE, AV_ROUND_UP) : INT64_MAX;
    *firstSample = n0;
    _standIn = NO;
    if (_drp) {
        // Atmos from the continuous DRP decode when it has (or soon will have) these
        // frames; otherwise the lossless bed below, in the same 12-channel format.
        // The first request (init segment) may wait for DRP's one-time plugin scan.
        NSData *f = [_drpStream framesFrom:n0 to:n1 wait:_initializing ? 40 : 8];
        if (f) { pushPCM24(out, f.bytes, (int64_t)f.length / kFrameBytes, n0); return; }
        _standIn = YES;
    }
    const int nch = _outLayout.nb_channels;
    size_t have = 0;
    int32_t **pcm = _parts ? [self albumPCMFrom:n0 to:MIN(n1, _albumSamples) count:&have]
                           : [self decode:raw eof:eof from:n0 to:n1 count:&have];
    if (!pcm) return;

    if (_pcm714) {   // interleave as 24-bit (with DRP this is the bed stand-in, heights silent)
        NSMutableData *fb = [NSMutableData dataWithLength:have * kFrameBytes];
        uint8_t *d = fb.mutableBytes;
        for (size_t j = 0; j < have; j++)
            for (int c = 0; c < nch; c++) {
                uint32_t v = (uint32_t)pcm[c][j];
                *d++ = (uint8_t)(v >> 8); *d++ = (uint8_t)(v >> 16); *d++ = (uint8_t)(v >> 24);
            }
        pushPCM24(out, fb.bytes, (int64_t)have, n0);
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
            av_channel_layout_copy(&fr->ch_layout, &_outLayout);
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

static void freePCM(int32_t **pcm, int nch) {
    for (int c = 0; pcm && c < nch; c++) free(pcm[c]);
    free(pcm);
}

// Decode `raw` to 32-bit planar samples in the output layout, exactly [n0, n1) of the
// source's own timeline (fewer at its end; gaps are padded with silence). NULL on failure.
- (int32_t **)decode:(PktList *)raw eof:(BOOL)eof from:(int64_t)n0 to:(int64_t)n1 count:(size_t *)count {
    const int64_t sr = _outRate;
    const int nch = _outLayout.nb_channels;
    // Channels go to the ALAC encoder in FFmpeg's native 5.1 order (FL FR FC LFE BL BR);
    // the encoder and Apple's decoder handle ALAC's own ordering.  (Verified against
    // FFmpeg's decode of the source; an earlier reorder here compensated for a test
    // file whose front channels had been rotated by FFmpeg's encoder.)
    SwrContext *swr = NULL;
    swr_alloc_set_opts2(&swr, &_outLayout, AV_SAMPLE_FMT_S32P, (int)sr, &_dec->ch_layout, _dec->sample_fmt, _dec->sample_rate, 0, NULL);
    if (swr && _dec->ch_layout.nb_channels > 2 && _dec->ch_layout.order != AV_CHANNEL_ORDER_UNSPEC) {
        double *mx = calloc((size_t)_outLayout.nb_channels * _dec->ch_layout.nb_channels, sizeof(double));
        buildMatrix(&_dec->ch_layout, &_outLayout, mx);
        swr_set_matrix(swr, mx, _dec->ch_layout.nb_channels);
        free(mx);
    }
    if (!swr || swr_init(swr) < 0) { swr_free(&swr); return NULL; }

    size_t cap = 0, have = 0;
    int32_t **pcm = calloc(nch, sizeof(int32_t *));
    int64_t pos = AV_NOPTS_VALUE;   // sample index of the next decoded sample
    BOOL done = NO;
    avcodec_flush_buffers(_dec);
    AVFrame *fr = av_frame_alloc();
    int32_t *tmp[16] = {0}; int tmpCap = 0;
    // TrueHD/MLP: one frame per packet once the decoder has synced, so the first
    // frame's position is that of the packet just sent (the decoder's own timestamp
    // is a guess when that packet is inside a lace).
    int64_t *auPos = [self accessUnitPositions:raw rate:sr];
    for (int i = 0; i <= raw->n && !done; i++) {
        if (i < raw->n) { if (avcodec_send_packet(_dec, raw->p[i]) < 0) continue; }
        else if (eof) avcodec_send_packet(_dec, NULL);
        else break;
        while (!done && avcodec_receive_frame(_dec, fr) >= 0) {
            if (pos == AV_NOPTS_VALUE && auPos && i < raw->n && auPos[i] != AV_NOPTS_VALUE) pos = auPos[i];
            if (pos == AV_NOPTS_VALUE) {
                int64_t t = fr->best_effort_timestamp;
                if (t == AV_NOPTS_VALUE) { av_frame_unref(fr); continue; }
                // Container timestamps are often ms-rounded: snap to the codec's frame
                // grid, anchored at the stream's first timestamp, so every segment
                // derives the same sample positions (exact for constant frame sizes).
                int64_t st0 = _fmt->streams[_a.st]->start_time;
                if (st0 == AV_NOPTS_VALUE) st0 = 0;
                AVRational str = (AVRational){1, (int)sr};
                int64_t base = av_rescale_q(st0, _a.tb, str), rel = av_rescale_q(t - st0, _a.tb, str);
                // Sample-exact timestamps (WAV, WavPack, FLAC files) are used as they are:
                // a seek in a WAV lands between multiples of its packet size.
                BOOL exact = av_cmp_q(_a.tb, str) == 0;
                if (!exact && fr->nb_samples > 0) rel = (rel + fr->nb_samples / 2) / fr->nb_samples * fr->nb_samples;
                pos = base + rel;
            }
            if (fr->nb_samples > tmpCap) { tmpCap = fr->nb_samples; for (int c = 0; c < nch; c++) tmp[c] = realloc(tmp[c], tmpCap * 4); }
            int got = swr_convert(swr, (uint8_t **)tmp, tmpCap, (const uint8_t **)fr->extended_data, fr->nb_samples);
            for (int j = 0; j < got; j++, pos++) {
                if (pos < n0) continue;
                if (pos >= n1) { done = YES; break; }
                while (n0 + (int64_t)have < pos) {   // gap in the source audio: pad with silence
                    if (have == cap) { cap = cap ? cap * 2 : 1 << 16; for (int c = 0; c < nch; c++) pcm[c] = realloc(pcm[c], cap * 4); }
                    for (int c = 0; c < nch; c++) pcm[c][have] = 0;
                    have++;
                }
                if (have == cap) { cap = cap ? cap * 2 : 1 << 16; for (int c = 0; c < nch; c++) pcm[c] = realloc(pcm[c], cap * 4); }
                for (int c = 0; c < nch; c++) pcm[c][have] = tmp[c][j];
                have++;
            }
            av_frame_unref(fr);
        }
    }
    for (int c = 0; c < 16; c++) free(tmp[c]);
    free(auPos);
    swr_free(&swr);

    av_frame_free(&fr);
    *count = have;
    return pcm;
}

// 24-bit 7.1.4 frames (kFrameBytes each) -> PCM packets starting at sample n0,
// pts in samples (1/sr) as in the ALAC path.
static const int kPcmPacketSamples = 1024;
static void pushPCM24(PktList *out, const uint8_t *frames, int64_t n, int64_t n0) {
    for (int64_t q = 0; q < n; q += kPcmPacketSamples) {
        int m = (int)MIN((int64_t)kPcmPacketSamples, n - q);
        AVPacket *pk = av_packet_alloc();
        if (av_new_packet(pk, m * kFrameBytes) < 0) { av_packet_free(&pk); return; }
        memcpy(pk->data, frames + q * kFrameBytes, (size_t)m * kFrameBytes);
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
static AVPacket *annexBToAVCC(const AVPacket *in) {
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
            if (type != 7 && type != 8 && type != 9) {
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
    __block int64_t lastPts = INT64_MIN, endPts = AV_NOPTS_VALUE, base = AV_NOPTS_VALUE, nOut = 0;
    __block BOOL first = YES, started = NO, ended = NO;
    AVStream *vst = _fmt->streams[_v.st];
    AVRational rate = vst->avg_frame_rate.num > 0 ? vst->avg_frame_rate : vst->r_frame_rate;
    AVRational frameDur = (AVRational){ rate.den, rate.num };   // seconds per frame
    BOOL cadence = _vCadence;
    void (^drainEncoder)(void) = ^{
        while (avcodec_receive_packet(enc, ep) >= 0) {
            AVPacket *q = annexBToAVCC(ep);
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
        T.baseDts = (uint64_t)R(sorted[0]);
        for (int i = 0; i < l->n; i++) {
            int64_t dts = R(sorted[i]);
            T.dur[i] = (uint32_t)MAX(1, R(sorted[i + 1]) - dts);
            int64_t c = R(pktTime(l->p[i]) + off) - dts;
            T.cto[i] = (int32_t)MAX(0, c);
        }
        free(sorted);
    } else if (_transcode) {
        AVRational str = (AVRational){1, _outRate};
        T.baseDts = (uint64_t)(av_rescale_q(l->p[0]->pts, str, ots) + av_rescale_q(kPresentationOffsetUs, AV_TIME_BASE_Q, ots));
        for (int i = 0; i < l->n; i++) T.dur[i] = (uint32_t)MAX(1, av_rescale_q(l->p[i]->duration, str, ots));
    } else {
        T.baseDts = (uint64_t)MAX(0, R(pktTime(l->p[0]) + off));
        BOOL constFrames = tr->frameSize > 0 && (int)tr->timescale == _fmt->streams[tr->st]->codecpar->sample_rate;
        for (int i = 0; i < l->n; i++) {
            if (constFrames) { T.dur[i] = (uint32_t)tr->frameSize; continue; }
            int64_t t0 = pktTime(l->p[i]);
            int64_t t1 = i + 1 < l->n ? pktTime(l->p[i + 1]) : (next != AV_NOPTS_VALUE ? next : t0 + l->p[i]->duration);
            T.dur[i] = (uint32_t)MAX(1, R(t1) - R(t0));
        }
    }
#undef R
    return T;
}

// --- Init segment: let libavformat's mp4 muxer build the moov (it writes
// correct avcC/hvcC and a dec3 box including the JOC extension), then keep
// only ftyp+moov and read back the track ids and timescales it chose.
static int memWrite(void *opaque, const uint8_t *buf, int size) {
    [(__bridge NSMutableData *)opaque appendBytes:buf length:size];
    return size;
}

// 'hev1' sources carry VPS/SPS/PPS in-band and an hvcC with no parameter-set
// arrays; under 'hvc1' AVFoundation needs them in hvcC.  Extract them from the
// first keyframe and hand them to the muxer as Annex-B extradata (movenc
// converts that into a complete hvcC).
static void fillHEVCParameterSets(AVCodecParameters *par, const AVPacket *key) {
    const uint8_t *x = par->extradata;
    BOOL hvcc = par->extradata_size >= 23 && x[0] == 1;
    if (!hvcc || x[22] != 0) return;            // Annex-B, or arrays already present
    int lenSize = (x[21] & 3) + 1;
    NSMutableData *annexb = [NSMutableData data];
    static const uint8_t sc[4] = {0, 0, 0, 1};
    for (int o = 0; o + lenSize <= key->size; ) {
        uint32_t n = 0;
        for (int i = 0; i < lenSize; i++) n = n << 8 | key->data[o + i];
        o += lenSize;
        if (n == 0 || o + (int)n > key->size) break;
        int type = (key->data[o] >> 1) & 0x3f;
        if (type >= 32 && type <= 34) { [annexb appendBytes:sc length:4]; [annexb appendBytes:key->data + o length:n]; }
        o += (int)n;
    }
    if (annexb.length == 0) return;
    av_freep(&par->extradata);
    par->extradata = av_mallocz(annexb.length + AV_INPUT_BUFFER_PADDING_SIZE);
    memcpy(par->extradata, annexb.bytes, annexb.length);
    par->extradata_size = (int)annexb.length;
}

// libavformat's mp4 muxer omits the JOC extension (flag_ec3_extension_type_a,
// complexity_index_type_a) from dec3 when the E-AC-3 stream has a dependent
// substream (7.1 bed).  Without it AVPlayer decodes the bed only.  Append it.
// The true complexity index (object count) lives in the bitstream's addbsi and
// is not exposed by libavformat; 16 (the value seen in 5.1-bed JOC streams and
// the maximum for streaming bitrates) is used.
static const uint32_t kContainerSkip[][2] = {   // box type, bytes before first child
    {'moov', 0}, {'trak', 0}, {'mdia', 0}, {'minf', 0}, {'stbl', 0}, {'stsd', 8}, {'ec-3', 28} };

static BOOL dec3HasJOCExtension(const uint8_t *b, uint32_t sz) {
    // payload: data_rate(13) num_ind_sub(3) then per substream 3 bytes (+1 if num_dep_sub>0)
    if (sz < 8 + 2) return YES;
    const uint8_t *p = b + 8; uint32_t len = sz - 8;
    int nind = (p[1] & 7) + 1; uint32_t need = 2;
    for (int i = 0; i < nind; i++) {
        if (need + 3 > len) return YES;
        int ndep = (p[need + 2] >> 1) & 0xF;
        need += ndep ? 4 : 3;
    }
    return len > need;
}

static BOOL patchDec3(NSMutableData *buf, NSUInteger o, NSUInteger end) {
    while (o + 8 <= end) {
        uint8_t *d = buf.mutableBytes;
        uint32_t sz = rd32(d + o), type = rd32(d + o + 4);
        if (sz < 8 || o + sz > end) return NO;
        if (type == 'dec3') {
            if (dec3HasJOCExtension(d + o, sz)) return NO;
            static const uint8_t ext[2] = { 0x01, 16 };
            [buf replaceBytesInRange:NSMakeRange(o + sz, 0) withBytes:ext length:2];
            uint32_t nsz = CFSwapInt32HostToBig(sz + 2);
            [buf replaceBytesInRange:NSMakeRange(o, 4) withBytes:&nsz];
            return YES;
        }
        for (size_t i = 0; i < sizeof kContainerSkip / sizeof kContainerSkip[0]; i++) {
            if (type != kContainerSkip[i][0]) continue;
            if (patchDec3(buf, o + 8 + kContainerSkip[i][1], o + sz)) {
                uint32_t nsz = CFSwapInt32HostToBig(sz + 2);
                [buf replaceBytesInRange:NSMakeRange(o, 4) withBytes:&nsz];
                return YES;
            }
        }
        o += sz;
    }
    return NO;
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
    // The muxer must see audio packets to build dec3/esds.  If the audio starts
    // later than the first segment, take it from the first segment that has some.
    for (NSUInteger k = 1; _a.st >= 0 && realCount(&al) == 0 && k < MIN(_nseg, 20); k++) {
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
            if ([self setupTranscode]) return NO;
            [self describeTranscode];
            _audioSummary = [_audioSummary stringByAppendingString:@" (Dolby Reference Player found but failed to decode)"];
            [self readTags];   // audioBrief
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
        if (in->codecpar->codec_id == AV_CODEC_ID_HEVC) {
            os->codecpar->codec_tag = MKTAG('h', 'v', 'c', '1');
            if (vl.n > 0) fillHEVCParameterSets(os->codecpar, vl.p[0]);
        }
        outIndex[t] = nout++;
    }
    AVDictionary *opt = NULL;
    av_dict_set(&opt, "movflags", "frag_custom+delay_moov+default_base_moof", 0);
    av_dict_set(&opt, "use_editlist", "0", 0);
    BOOL ok = avformat_write_header(oc, &opt) >= 0;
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
    av_write_trailer(oc);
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

// --- Media segment: moof (one traf per track) + mdat, written directly.
- (NSData *)mediaSegment:(NSUInteger)k {
    if (k >= _nseg) return nil;
    NSData *cached = [_cache objectForKey:@(k)];
    if (cached) return cached;

    NSData *result;
    BOOL standIn = NO;
    @synchronized (self) {
        PktList vl = {0}, al = {0}; int64_t vn, an; BOOL eof;
        [self collect:k video:&vl audio:&al vNext:&vn aNext:&an eof:&eof];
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
    if (!standIn) [_cache setObject:result forKey:@(k)];
    return result;
}

@end
