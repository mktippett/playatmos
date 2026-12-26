#import "DRPStream.h"
#import "Packets.h"
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

static NSString *drpResources(NSString *app) {
    return [app stringByAppendingPathComponent:@"Contents/Frameworks/GStreamer.framework/Versions/1_16/Resources"];
}

NSString *findDRP(void) {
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

static const int64_t kDrpAheadFrames = 40 * 48000;  // decode at most this far past the request
// Keep this much before it: the latest request runs ~15 s ahead of the playhead, so
// skips back of up to ~100 s stay in the window (a restart would mean minutes of bed
// deep into a film).  Window ~160 s x 1.7 MB/s = ~280 MB.
static const int64_t kDrpBehindFrames = 120 * 48000;
static const int64_t kDrpCatchupFrames = 60 * 48000;// wait for the decoder (~2 s) when it is at most this far behind

// Holes in the stream (lost access units, AUs): DRP outputs 40 frames per AU fed, wherever the AU
// belongs, so the feeder finds holes by the timestamps and the reader fills them with silence.
// Measured (about 100 holes): after a jump DRP fades out within one AU, repeats that until the next
// major sync, goes on with Atmos there, and has output exactly one AU less than it was fed.  But if
// the first AU after the jump is itself a major sync, it stops for good.  So after a hole it gets
// one ordinary AU, then a major sync.
enum { kAU = 40,                // frames per AU at 48 kHz
       kFadeEnd = 32,           // DRP's output runs 8 frames early: its fade-out ends here in the AU after the jump
       kConfirm = 60,           // a jump is confirmed by the timestamps of this many AUs, at least three,
       kLookahead = 1024,       // within this many (they can be 120 AUs apart)
       kMaxOverlap = 12000 };   // AUs (10 s); if the timestamps jump back further, Atmos ends
static const double kJitter = 1.5;   // AUs; timestamps rounded to 1 ms differ by up to 1.2
// Being off by less than 40 ms (in AUs) is left alone: every cut costs up to 0.1 s of sound.  It is
// measured from the start of the film, so small holes are made good once they add up to this.
static const double kWorthCutting = 48;
enum { kRefCount = 1000 };           // timestamps averaged for that reference
typedef struct { int64_t at, frames; } Hole;   // silence to insert before DRP's output frame `at`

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
    BOOL _stalled;          // the feeder can't read the file at the moment
    NSMutableData *_holes;  // Hole records not yet reached by the reader
}

- (instancetype)initWithApp:(NSString *)app path:(NSString *)path stream:(int)st firstFrame:(int64_t)p0 {
    if ((self = [super init])) {
        _app = app; _path = path; _st = st; _p0 = p0;
        _cv = [NSCondition new];
        _buf = [NSMutableData data];
        _holes = [NSMutableData data];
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
    _buf.length = _holes.length = 0; _bufStart = _decoded = _p0;
    _ended = _complete = _fedAll = _stalled = NO;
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

- (void)setStalled:(BOOL)on gen:(unsigned)gen {
    [_cv lock];
    if (gen == _gen) { _stalled = on; [_cv broadcast]; }
    [_cv unlock];
}

// The feeder's file access.  A lost access unit would shift the audio for the rest of the film,
// and DRP can't be restarted midway, so FFmpeg never gets to see a failed read (it would skip
// data or report the end of the file): the read is repeated at the same byte until it works or
// this decode is no longer wanted.  The file is reopened each time, in case the share was remounted.
typedef struct { __unsafe_unretained DRPStream *owner; unsigned gen; int fd; int64_t pos, size; const char *path; } FeedFile;

enum { kStallFails = 8 };   // ~2 s

static int feedRead(void *opaque, uint8_t *buf, int n) {
    FeedFile *ff = opaque;
    for (int fails = 0;; ) {
        ssize_t r = lseek(ff->fd, ff->pos, SEEK_SET) < 0 ? -1 : read(ff->fd, buf, (size_t)n);
        if (r < 0 && errno == EINTR) continue;
        if (r >= 0) {
            if (fails) NSLog(@"PlayAtmos: DRP feeder: reading again after %d failed reads", fails);
            if (fails >= kStallFails) [ff->owner setStalled:NO gen:ff->gen];
            ff->pos += r;
            return r ? (int)r : AVERROR_EOF;
        }
        if (!fails++) NSLog(@"PlayAtmos: DRP feeder: read error (%s), trying again", strerror(errno));
        if (fails == kStallFails) [ff->owner setStalled:YES gen:ff->gen];   // not just a hiccup: requests stop waiting
        usleep(250000);
        if (![ff->owner current:ff->gen]) return AVERROR_EXIT;
        int fd = open(ff->path, O_RDONLY | O_CLOEXEC); struct stat st;
        if (fd >= 0 && !fstat(fd, &st) && (!ff->size || st.st_size == ff->size)) {
            if (ff->fd >= 0) close(ff->fd);
            ff->fd = fd; ff->size = st.st_size;
        }
        else if (fd >= 0) close(fd);
    }
}

static int64_t feedSeek(void *opaque, int64_t off, int whence) {
    FeedFile *ff = opaque;
    whence &= ~AVSEEK_FORCE;
    if (whence == AVSEEK_SIZE) return ff->size ?: AVERROR(EIO);
    int64_t to = whence == SEEK_SET ? off : whence == SEEK_CUR ? ff->pos + off : whence == SEEK_END ? ff->size + off : -1;
    return to < 0 ? AVERROR(EINVAL) : (ff->pos = to);
}

static BOOL writeAll(int fd, const AVPacket *pk) {
    const uint8_t *b = pk->data; size_t left = (size_t)pk->size;
    while (left) {
        ssize_t w = write(fd, b, left);
        if (w < 0 && errno == EINTR) continue;
        if (w <= 0) return NO;
        b += w; left -= (size_t)w;
    }
    return YES;
}

static BOOL isMajorSync(const AVPacket *pk) { return pk->size >= 8 && !memcmp(pk->data + 4, "\xf8\x72\x6f\xba", 4); }

// Drops the first packet of the queue (the caller owns it from then on).
static AVPacket *popFirst(PktList *q) {
    AVPacket *pk = q->p[0];
    memmove(q->p, q->p + 1, sizeof(AVPacket *) * (size_t)--q->n);
    return pk;
}

// How far (in AUs) a packet's timestamp is from where counting puts it; NAN without a timestamp.
- (double)offsetOf:(const AVPacket *)pk timeBase:(AVRational)tb index:(int64_t)idx {
    int64_t t = pktTime(pk);
    return t == AV_NOPTS_VALUE ? NAN : (av_rescale_q(t, tb, (AVRational){1, 48000}) - _p0) / (double)kAU - idx;
}

- (void)addHole:(int64_t)frames at:(int64_t)at gen:(unsigned)gen {
    NSLog(@"PlayAtmos: DRP feeder: %.1f ms missing at %.3f s of its output", frames / 48.0, at / 48000.0);
    Hole h = { at, frames };
    [_cv lock];
    if (gen == _gen) [_holes appendBytes:&h length:sizeof h];
    [_cv unlock];
}

// Feeder: every packet of the TrueHD stream, in file order, from its first one; at a hole
// (see kAU) also not those up to the AU before the next major sync.
- (void)feed:(unsigned)gen to:(NSFileHandle *)wh {
    BOOL all = NO;
    const char *path = _path.fileSystemRepresentation; struct stat st;
    FeedFile ff = { .owner = self, .gen = gen, .path = path, .fd = open(path, O_RDONLY | O_CLOEXEC) };
    if (ff.fd >= 0 && !fstat(ff.fd, &st)) ff.size = st.st_size;
    AVFormatContext *f = avformat_alloc_context();
    f->pb = avio_alloc_context(av_malloc(65536), 65536, 0, &ff, feedRead, NULL, feedSeek);
    AVIOContext *pb = f->pb;   // ours to free, also when opening fails
    if (avformat_open_input(&f, path, NULL, NULL) >= 0 && avformat_find_stream_info(f, NULL) >= 0 && _st < (int)f->nb_streams) {
        for (unsigned i = 0; i < f->nb_streams; i++) f->streams[i]->discard = (int)i == _st ? AVDISCARD_DEFAULT : AVDISCARD_ALL;
        AVRational tb = f->streams[_st]->time_base;
        PktList q = {0};           // read, not yet fed; normally one packet
        AVPacket *prev = NULL;     // while cutting: the last AU, if it isn't a major sync
        int fd = wh.fileDescriptor, n = 0;
        int64_t idx = 0;           // timeline position of q's first packet, in AUs from _p0
        int64_t next = 0, fed = 0; // position after the last AU fed; how many AUs DRP outputs for those fed
        double sum = 0; int nts = 0;   // offsets of the first timestamps: their mean is the rounding of _p0
        BOOL eof = NO, cut = NO, ok = YES;
        while (ok) {
            // One packet.  If its timestamp is off, read on: a hole if the next ones agree with it, not
            // just one bad timestamp.  Their mean, over some length, gives the size to the AU.
            double first = NAN, total = 0; int nt = 0; BOOL off = NO, agree = YES;
            for (int i = 0; agree && i < kLookahead && (nt < 3 || i < kConfirm); i++) {
                while (i >= q.n && !eof) {
                    AVPacket *pk = av_packet_alloc();
                    if (av_read_frame(f, pk) < 0) eof = YES;
                    if (!eof && pk->stream_index == _st) pl_push(&q, pk); else av_packet_free(&pk);
                    if ((++n & 255) == 0 && ![self current:gen]) { eof = YES; ok = NO; }
                }
                if (i >= q.n) break;
                double o = [self offsetOf:q.p[i] timeBase:tb index:idx + i];
                if (i == 0) {
                    off = !isnan(o) && nts && fabs(o - sum / nts) > kWorthCutting;
                    if (!off && !isnan(o) && nts < kRefCount) { sum += o; nts++; }
                    if (!off) break;
                    first = o;
                }
                if (!isnan(o)) { total += o; nt++; agree = fabs(o - first) <= kJitter; }
            }
            if (!ok || !q.n) { all = ok && [self current:gen]; break; }
            int64_t d = off && agree && nt >= 3 ? llround(total / nt - sum / nts) : 0;
            if (d) {
                idx += d;
                if (idx < next - kMaxOverlap) break;   // no way to stay in sync: the bed takes over
                // At least this packet is left out, so that DRP sees a jump in any case.
                cut = YES; av_packet_free(&prev);
                AVPacket *pk = popFirst(&q); av_packet_free(&pk); idx++;
                continue;
            }
            AVPacket *pk = popFirst(&q);
            if (cut && !(prev && idx >= next && isMajorSync(pk))) {
                av_packet_free(&prev);
                if (isMajorSync(pk)) av_packet_free(&pk); else prev = pk;
                idx++;
                continue;
            }
            if (cut) {   // recorded first, so that the reader knows before DRP gets there
                [self addHole:(idx - next) * kAU at:fed * kAU + kFadeEnd gen:gen];
                ok = writeAll(fd, prev);   // not counted in `fed`: DRP outputs one AU less
                av_packet_free(&prev); cut = NO;
            }
            ok = ok && writeAll(fd, pk);
            av_packet_free(&pk);
            fed++; next = ++idx;
        }
        av_packet_free(&prev); pl_free(&q);
    }
    if (f) avformat_close_input(&f);
    av_freep(&pb->buffer); avio_context_free(&pb);
    if (ff.fd >= 0) close(ff.fd);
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
    int64_t out = 0;   // frames DRP has output, not counting what is inserted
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
        if (![self deliver:skip ? NULL : conv frames:(int64_t)frames from:out gen:gen]) break;
        out += (int64_t)frames;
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

// deliver:frames:gen: with the holes that lie in these frames (from DRP's output frame `out`) filled.
- (BOOL)deliver:(const uint8_t *)conv frames:(int64_t)n from:(int64_t)out gen:(unsigned)gen {
    for (;;) {
        Hole h = { INT64_MAX, 0 };
        [_cv lock];
        if (gen == _gen && _holes.length) {
            [_holes getBytes:&h length:sizeof h];
            if (h.at < out + n) [_holes replaceBytesInRange:NSMakeRange(0, sizeof h) withBytes:NULL length:0];
        }
        [_cv unlock];
        if (h.at >= out + n) return [self deliver:conv frames:n gen:gen];
        int64_t m = MAX(h.at - out, 0);
        if (m && ![self deliver:conv frames:m gen:gen]) return NO;
        static const uint8_t silence[kFrameBytes * 4800];
        for (int64_t left = h.frames; left > 0; left -= 4800)
            if (![self deliver:silence frames:MIN(left, 4800) gen:gen]) return NO;
        if (conv) conv += m * kFrameBytes;
        out += m; n -= m;
    }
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
        while (!_stopping && !_ended && !_stalled && (toEnd || _decoded < n1) && [_cv waitUntilDate:deadline]) ;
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
