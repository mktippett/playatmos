#import "SACD.h"
#import "DSD.h"
#include <fcntl.h>
#include <libavcodec/avcodec.h>
#include <sys/stat.h>
#include <unistd.h>

enum {
    kSector = 2048,
    kMasterTOC = 510,         // sector
    kFramesPerSecond = 75,
    kFrameBytes1 = 4704,      // one channel's DSD in a frame: 588 * 64 bits
    kFrameFloats = 4704,      // FFmpeg turns 8 bits into one sample (352.8 kHz)
    kDecimate = 4,            // from there to 88.2 kHz
    kRate = 88200,
    kFrameOut = kRate / kFramesPerSecond,
    kMaxTocSectors = 256,
    kScanSectors = 64,        // read at once while looking for or collecting frames
    kDecoders = 4,            // work side by side: one alone takes 0.7 s for a segment
};

static uint32_t be32(const uint8_t *p) { return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3]; }
static int be16(const uint8_t *p) { return p[0] << 8 | p[1]; }
// Minutes, seconds, frames; -1 if it isn't a time.
static int64_t timeAt(const uint8_t *p) { return p[1] < 60 && p[2] < kFramesPerSecond ? (p[0] * 60 + p[1]) * kFramesPerSecond + p[2] : -1; }

static NSString *textAt(const uint8_t *b, size_t size, size_t at, int charset) {
    if (at == 0 || at >= size) return nil;
    const size_t n = strnlen((const char *)b + at, size - at);
    if (!n) return nil;
    NSData *d = [NSData dataWithBytes:b + at length:n];
    CFStringEncoding cf = charset == 3 ? kCFStringEncodingShiftJIS : charset == 4 ? kCFStringEncodingEUC_KR : charset == 5 ? kCFStringEncodingGB_18030_2000
                        : charset == 6 ? kCFStringEncodingBig5 : kCFStringEncodingISOLatin1;
    NSString *s = [[NSString alloc] initWithData:d encoding:CFStringConvertEncodingToNSStringEncoding(cf)] ?: [[NSString alloc] initWithData:d encoding:NSISOLatin1StringEncoding];
    s = [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return s.length ? s : nil;
}

// Up to 8 languages, 4 bytes each: English if there is one, else the first.
static int pickLanguage(const uint8_t *count, const uint8_t *list) {
    for (int i = 0; i < MIN(*count, 8); i++) if (!memcmp(list + 4 * i, "en", 2)) return i;
    return 0;
}

@implementation SACDisc {
    int _fd;
    uint32_t _first, _last;    // sectors with the area's audio
    BOOL _cut;                 // the image ends before the area does
    int64_t _start, _frames;   // of the album, in frames of 1/75 s: where it starts in the area's time, and its length
    AVCodecContext *_dec[kDecoders];
}

+ (BOOL)isImage:(NSString *)path { return [path.pathExtension.lowercaseString isEqualToString:@"iso"]; }

- (void)dealloc {
    if (_fd >= 0) close(_fd);
    for (int i = 0; i < kDecoders; i++) avcodec_free_context(&_dec[i]);
}

- (int)rate { return kRate; }
- (int64_t)samples { return _frames * kFrameOut; }

// All of it, or NO: errno is then 0 if the file ends before.  A failed read is tried again once, as the image may be on a network share.
- (BOOL)read:(uint8_t *)buf sectors:(uint32_t)n at:(uint32_t)sector {
    for (int try = 0; try < 2; try++) {
        if (try) usleep(250000);
        size_t have = 0; const size_t want = (size_t)n * kSector;
        ssize_t r = 0;
        while (have < want && (r = pread(_fd, buf + have, want - have, (off_t)sector * kSector + (off_t)have)) > 0) have += (size_t)r;
        if (have == want) return YES;
        if (r == 0) { errno = 0; return NO; }   // the end of the file
    }
    return NO;
}

+ (instancetype)discAtPath:(NSString *)path message:(NSString **)message {
    SACDisc *d = [[SACDisc alloc] init];
    d->_fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    if (d->_fd < 0) { *message = errno == ENOENT ? @"Not found. Is its disk or share connected?" : [NSString stringWithFormat:@"Could not open the file: %s.", strerror(errno)]; return nil; }
    uint8_t m[kSector], text[kSector];
    if (![d read:m sectors:1 at:kMasterTOC] || memcmp(m, "SACDMTOC", 8)) { *message = @"This disc image isn't an SACD, the only kind PlayAtmos plays."; return nil; }
    // Two areas, each with its address and size here: stereo and multichannel.
    const uint32_t at[2] = { be32(m + 72), be32(m + 64) };
    const int size[2] = { be16(m + 86), be16(m + 84) };
    NSString *problem = nil;
    int areas = 0;
    for (int pass = 0; pass < 2; pass++)   // multichannel first
        for (int i = 0; i < 2; i++) {
            NSMutableData *toc = [NSMutableData dataWithLength:(NSUInteger)MAX(1, MIN(size[i], kMaxTocSectors)) * kSector];
            if (!at[i] || !size[i]) continue;
            if (![d read:toc.mutableBytes sectors:(uint32_t)(toc.length / kSector) at:at[i]]) { d->_readFailed |= errno != 0; continue; }
            if (memcmp(toc.bytes, pass ? "TWOCHTOC" : "MULCHTOC", 8)) continue;
            areas++;
            if (d->_tracks) continue;
            NSString *e = [d readArea:toc];
            if (e) { problem = problem ?: e; d->_tracks = nil; }
        }
    if (!d->_tracks) { *message = problem ?: @"The disc image has no audio that can be found."; return nil; }
    d->_otherArea = areas > 1 && d->_channels > 2;

    const int lang = pickLanguage(m + 128, m + 136);
    const BOOL haveText = [d read:text sectors:1 at:kMasterTOC + 1 + (uint32_t)lang];
    if (!haveText) d->_readFailed |= errno != 0;
    if (haveText && !memcmp(text, "SACDText", 8)) {
        const int cs = m[136 + 4 * lang + 2];
        // Positions of title, artist, publisher, copyright; four phonetic ones; the same for the disc (of a set).
        d->_title = textAt(text, kSector, (size_t)be16(text + 16), cs) ?: textAt(text, kSector, (size_t)be16(text + 32), cs);
        d->_artist = textAt(text, kSector, (size_t)be16(text + 18), cs) ?: textAt(text, kSector, (size_t)be16(text + 34), cs);
    }
    const int y = be16(m + 120);
    if (y >= 1999 && y < 2100) d->_year = @(y).stringValue;

    if (![d openDecoders]) { *message = @"Could not open the DSD decoder."; return nil; }
    return d;
}

// Tracks, their text and where the audio lies.  Returns what is wrong, or nil.
- (NSString *)readArea:(NSData *)toc {
    const uint8_t *t = toc.bytes;
    const int n = t[69];
    struct stat st;
    _channels = t[32];
    _compressed = (t[21] & 15) == 0;
    _first = be32(t + 72); _last = be32(t + 76);
    if (_channels != 2 && _channels != 5 && _channels != 6) return [NSString stringWithFormat:@"SACD audio with %d channels can't be played.", _channels];
    if (t[20] != 4 || !n || _last < _first) return @"The disc image is damaged (its table of contents makes no sense).";
    if (fstat(_fd, &st)) return @"Could not read the disc image.";
    if (st.st_size / kSector <= _first) return @"The disc image is incomplete: its audio is missing.";
    _cut = _last > st.st_size / kSector - 1;
    _last = (uint32_t)MIN((int64_t)_last, st.st_size / kSector - 1);   // cut short: silence from there on

    const uint8_t *times = NULL, *text = NULL;
    const int lang = pickLanguage(t + 80, t + 88);
    int texts = 0;
    for (NSUInteger o = kSector; o + kSector <= toc.length; o += kSector) {
        if (!memcmp(t + o, "SACDTRL2", 8)) times = t + o;
        if (!memcmp(t + o, "SACDTTxt", 8) && texts++ == lang) text = t + o;
    }
    if (!times) return @"The disc image is damaged (it doesn't say where the tracks are).";
    NSMutableArray<MediaTrack *> *tracks = [NSMutableArray array];
    int64_t last = -1, end = 0;
    for (int i = 0; i < n; i++) {
        const int64_t from = timeAt(times + 8 + 4 * i), len = timeAt(times + 8 + 1020 + 4 * i);
        if (from <= last || len < 0) return @"The disc image is damaged (its track times make no sense).";
        if (!i) _start = from;
        last = from; end = from + len;
        NSString *title = nil, *performer = nil, *composer = nil, *writer = nil;
        const size_t room = text ? toc.length - (size_t)(text - t) : 0;
        size_t p = text ? (size_t)be16(text + 8 + 2 * i) : 0;
        if (p && p + 4 < room) {
            // A count, then for each text its kind, a byte, and the text up to a zero; padded with zeros.
            const int items = text[p], cs = t[88 + 4 * lang + 2];
            p += 4;
            for (int k = 0; k < items; k++) {
                while (p < room && !text[p]) p++;
                if (p + 2 >= room) break;
                const int kind = text[p];
                NSString *s = textAt(text, room, p + 2, cs);
                if (kind == 1) title = s;
                else if (kind == 2) performer = s;
                else if (kind == 3) writer = s;
                else if (kind == 4) composer = s;
                p += 2 + strnlen((const char *)text + p + 2, room - p - 2) + 1;
            }
        }
        MediaTrack *tr = [[MediaTrack alloc] initWithNumber:i + 1 title:title ?: [NSString stringWithFormat:@"Track %d", i + 1]
                                                  performer:performer start:(from - _start) / (double)kFramesPerSecond];
        tr.composer = composer ?: writer;
        [tracks addObject:tr];
    }
    _frames = end - _start;
    if (_frames <= 0) return @"The disc image is damaged (its track times make no sense).";
    _tracks = tracks;
    return nil;
}

- (BOOL)openDecoders {
    const AVCodec *dc = avcodec_find_decoder(_compressed ? AV_CODEC_ID_DST : AV_CODEC_ID_DSD_MSBF);
    for (int i = 0; dc && i < kDecoders; i++) {
        AVCodecContext *x = _dec[i] = avcodec_alloc_context3(dc);
        x->sample_rate = kRate * kDecimate;
        av_channel_layout_default(&x->ch_layout, _channels);
        if (avcodec_open2(x, dc, NULL) < 0) return NO;
    }
    return dc != NULL;
}

// The disc knows best where its tracks start, the cue sheet what they are called: matched by number, so times in the
// sheet don't matter.  What the sheet doesn't say comes from the disc.
- (NSArray<MediaTrack *> *)tracksNamedBy:(CueSheet *)sheet artist:(NSString *)artist {
    NSMutableDictionary<NSNumber *, MediaTrack *> *named = [NSMutableDictionary dictionary];
    for (MediaTrack *t in sheet.tracks) named[@(t.number)] = t;
    NSMutableArray<MediaTrack *> *r = [NSMutableArray array];
    // A list of composers doesn't say who wrote which track; the disc may.
    const BOOL composer = isOneComposer(sheet.composer) || (sheet.composer && _tracks.count == 1);
    for (MediaTrack *t in _tracks) {
        MediaTrack *c = named[@(t.number)];
        // The sheet's artist and composer at the top are for all its tracks without one, or for the whole disc if it lists none.
        const BOOL listed = c || (sheet && !sheet.tracks.count);
        NSString *by = c.performer ?: listed && sheet.performer ? nil : t.performer;
        MediaTrack *u = [[MediaTrack alloc] initWithNumber:t.number title:c && !c.untitled ? c.title : t.title
                                                 performer:[by isEqualToString:artist ?: @""] ? nil : by start:t.start];
        u.composer = c.composer ?: listed && composer ? nil : t.composer;
        [r addObject:u];
    }
    return r;
}

- (AVFormatContext *)newFormat {
    AVFormatContext *f = avformat_alloc_context();
    AVStream *st = f ? avformat_new_stream(f, NULL) : NULL;
    if (!st) { avformat_free_context(f); return NULL; }
    st->codecpar->codec_type = AVMEDIA_TYPE_AUDIO;
    st->codecpar->codec_id = AV_CODEC_ID_DSD_MSBF;
    st->codecpar->sample_rate = kRate;
    st->codecpar->ch_layout = _channels == 2 ? (AVChannelLayout)AV_CHANNEL_LAYOUT_STEREO
                            : _channels == 5 ? (AVChannelLayout)AV_CHANNEL_LAYOUT_5POINT0 : (AVChannelLayout)AV_CHANNEL_LAYOUT_5POINT1;
    st->time_base = (AVRational){1, kRate};
    st->start_time = f->start_time = 0;
    st->duration = self.samples;
    f->duration = av_rescale(self.samples, AV_TIME_BASE, kRate);
    if (_title) av_dict_set(&f->metadata, "album", _title.UTF8String, 0);
    if (_artist) av_dict_set(&f->metadata, "artist", _artist.UTF8String, 0);
    return f;
}

// --- Audio -----------------------------------------------------------------
// Each sector starts with a byte that says how many packets and how many frame starts it has; two bytes
// for each packet (starts a frame, kind, length); and for each frame start its time.

typedef struct { int packets, starts; BOOL dst; const uint8_t *info, *times, *data; int timeSize; } SectorHead;

static BOOL sectorHead(const uint8_t *s, SectorHead *h) {
    h->packets = s[0] >> 5; h->starts = s[0] >> 2 & 7; h->dst = s[0] & 1;
    h->timeSize = h->dst ? 4 : 3;
    h->info = s + 1;
    h->times = h->info + 2 * h->packets;
    h->data = h->times + h->timeSize * h->starts;
    size_t n = (size_t)(h->data - s);
    for (int i = 0; i < h->packets; i++) n += (size_t)(be16(h->info + 2 * i) & 0x7ff);
    return h->packets > 0 && n <= kSector;
}

// A sector from which reading on meets the start of `frame`; found by the times, as frames differ in size.
- (uint32_t)sectorBefore:(int64_t)frame buffer:(uint8_t *)buf {
    uint32_t lo = _first, hi = _last;   // the wanted one is in [lo, hi]
    while (hi - lo > kScanSectors) {
        const uint32_t mid = lo + (hi - lo) / 2, n = MIN((uint32_t)kScanSectors / 2, hi - mid);
        int64_t t = -1; uint32_t where = mid;
        if ([self read:buf sectors:n at:mid])
            for (uint32_t i = 0; i < n && t < 0; i++) {
                SectorHead h;
                if (sectorHead(buf + i * kSector, &h) && h.starts) { t = timeAt(h.times); where = mid + i; }
            }
        if (t >= 0 && t <= frame) lo = where; else hi = mid;
    }
    return lo;
}

// An encoder stores a frame of a DST area uncompressed when it can't be made smaller.  FFmpeg (8.1) returns noise
// for those, without an error: it writes the bytes side by side and then takes every fourth.  So such a frame is
// turned into a compressed one with the same bits, predicting nothing (each bit costs about one).  Another decoder
// for them would not do: the DSD filter runs on from frame to frame inside this one.
static NSData *compressedFrame(NSData *stored, int channels) {
    const NSUInteger want = (NSUInteger)(kFrameBytes1 * channels);
    const uint8_t *d = (const uint8_t *)stored.bytes + 1;
    if (stored.length < want + 1 || (d[-1] & 0x3f)) return nil;
    const size_t cap = want * 9 + 256;            // bits, one per byte; about 1% more than the data has
    uint8_t *bits = calloc(cap, 1); __block size_t n = 0;
    void (^put)(unsigned, int) = ^(unsigned v, int count) { while (count-- > 0) bits[n++] = v >> count & 1; };
    put(0x3f, 6);                                 // compressed; one segment for all; one filter and table for all channels
    put(0, channels);                             // use the table from the first bit on
    put(0, 7); put(0, 1); put(0, 9);              // a filter with one coefficient, 0
    put(0, 6); put(0, 1); put(127, 7);            // a table with one probability, 128 of 256
    put(0, 1);
    // Arithmetic coder, the counterpart of FFmpeg's ac_get: `low` is where the interval starts, `a` its size.
    unsigned a = 4095, low = 0;
    for (size_t i = 0; i <= kFrameBytes1 * 8; i++) {
        for (int c = 0; c < (i ? channels : 1); c++) {
            const size_t t = i - 1;               // the first bit coded isn't part of the sound
            const unsigned q = (a >> 8 | (a >> 7 & 1)) * (i ? 128 : 1);
            if (i ? d[(t >> 3) * (size_t)channels + (size_t)c] >> (7 - (t & 7)) & 1 : 1) a -= q;
            else {
                low += a - q; a = q;
                if (low > 4095) { low &= 4095; size_t k = n; while (bits[--k]) bits[k] = 0; bits[k] = 1; }   // carry
            }
            for (; a < 2048 && n + 64 < cap; a <<= 1) { bits[n++] = low >> 11 & 1; low = low << 1 & 4095; }
        }
    }
    put(low, 12);
    NSMutableData *out = [NSMutableData dataWithLength:n / 8 + 8];
    uint8_t *o = out.mutableBytes;
    for (size_t i = 0; i < n; i++) o[i >> 3] |= bits[i] << (7 - (i & 7));
    free(bits);
    return out;
}

// Decode one frame to floats, planar: channel c at out + c * stride.  out may be NULL.
- (BOOL)decode:(NSData *)data with:(AVCodecContext *)c to:(float *)out stride:(size_t)stride {
    if (!_compressed && data.length != (NSUInteger)(kFrameBytes1 * _channels)) return NO;
    if (_compressed && data.length && !(*(const uint8_t *)data.bytes & 0x80)) data = compressedFrame(data, _channels);
    if (!data.length) return NO;
    AVPacket *pk = av_packet_alloc();
    AVFrame *fr = av_frame_alloc();
    BOOL ok = NO;
    if (av_new_packet(pk, (int)data.length) >= 0) {
        memcpy(pk->data, data.bytes, data.length);
        ok = avcodec_send_packet(c, pk) >= 0 && avcodec_receive_frame(c, fr) >= 0 && fr->nb_samples == kFrameFloats && fr->ch_layout.nb_channels == _channels;
    }
    if (ok && out && fr->format == AV_SAMPLE_FMT_FLTP)
        for (int ch = 0; ch < _channels; ch++) memcpy(out + (size_t)ch * stride, fr->extended_data[ch], kFrameFloats * sizeof(float));
    else if (ok && out && fr->format == AV_SAMPLE_FMT_FLT) {
        const float *x = (const float *)fr->data[0];
        for (int ch = 0; ch < _channels; ch++) for (int i = 0; i < kFrameFloats; i++) out[(size_t)ch * stride + (size_t)i] = x[i * _channels + ch];
    } else if (out) ok = NO;
    av_frame_free(&fr);
    av_packet_free(&pk);
    return ok;
}

// The frames [f0, f1) of the area's time as they are on the disc; those not found are missing.
- (NSDictionary<NSNumber *, NSData *> *)framesFrom:(int64_t)f0 to:(int64_t)f1 {
    NSMutableDictionary<NSNumber *, NSData *> *found = [NSMutableDictionary dictionary];
    uint8_t *buf = calloc(kScanSectors, kSector);
    const NSUInteger cap = (NSUInteger)(kFrameBytes1 * _channels) + 1024;
    NSMutableData *cur = nil;    // the frame being collected, nil: none that is wanted
    int64_t frame = -1; BOOL past = NO;
    for (uint32_t s = [self sectorBefore:f0 buffer:buf]; s <= _last && !past; ) {
        const uint32_t n = MIN((uint32_t)kScanSectors, _last - s + 1);
        const BOOL ok = [self read:buf sectors:n at:s];
        s += n;
        if (!ok) { cur = nil; continue; }
        for (uint32_t i = 0; i < n && !past; i++) {
            SectorHead h;
            if (!sectorHead(buf + i * kSector, &h)) { cur = nil; continue; }
            const uint8_t *p = h.data;
            for (int k = 0, begun = 0; k < h.packets; k++) {
                const int info = be16(h.info + 2 * k), len = info & 0x7ff;
                if ((info >> 11 & 7) == 2) {   // audio
                    if (info & 0x8000) {
                        if (cur) found[@(frame)] = cur;   // complete, now that the next one starts
                        frame = begun < h.starts ? timeAt(h.times + h.timeSize * begun) : -1;
                        begun++;
                        if (frame >= f1) { cur = nil; past = YES; break; }
                        cur = frame >= f0 ? [NSMutableData data] : nil;
                    }
                    [cur appendBytes:p length:(NSUInteger)len];
                    if (cur.length > cap) cur = nil;   // damaged
                }
                p += len;
            }
        }
    }
    // The area's last frame; but where an image was cut short it is unfinished, and FFmpeg would make noise of a DST one.
    if (cur && !past && !_cut) found[@(frame)] = cur;
    free(buf);
    return found;
}

// Frames [f0, f1) as floats.  Returns how many of the album's could be read and decoded; the others stay silent.
- (int64_t)decodeFrom:(int64_t)f0 to:(int64_t)f1 into:(float *)out stride:(size_t)stride {
    NSDictionary<NSNumber *, NSData *> *found = [self framesFrom:f0 to:f1];
    const int64_t each = (f1 - f0 + kDecoders - 1) / kDecoders;
    int64_t good[kDecoders] = {0}, *goodp = good;
    dispatch_apply(kDecoders, DISPATCH_APPLY_AUTO, ^(size_t i) {
        const int64_t a = f0 + (int64_t)i * each, b = MIN(f1, a + each);
        // FFmpeg's DSD filter runs on from one frame into the next, so each decoder starts one early.
        for (int64_t f = a - 1; f < b; f++) {
            NSData *d = found[@(f)];
            if (d && [self decode:d with:self->_dec[i] to:f < a ? NULL : out + (f - f0) * kFrameFloats stride:stride])
                goodp[i] += f >= a && f >= self->_start && f < self->_start + self->_frames;
        }
    });
    int64_t n = 0;
    for (int i = 0; i < kDecoders; i++) n += good[i];
    return n;
}

- (int32_t **)pcmFrom:(int64_t)n0 to:(int64_t)n1 missing:(BOOL *)missing {
    const int nch = _channels == 2 ? 2 : 6;
    if (n1 <= n0 || n0 < 0) return NULL;
    // Positions in the 352.8 kHz stream, counted from the album's start; the filter reaches kHalf to both sides.
    const int kHalf = dsdReach(kDecimate);
    const int64_t x0 = n0 * kDecimate + kDSDDelay - kHalf, x1 = (n1 - 1) * kDecimate + kDSDDelay + kHalf + 1;
    // One frame more before it: FFmpeg's DSD filter starts from silence in the first one.
    const int64_t f0 = (x0 + kFrameFloats) / kFrameFloats - 2, f1 = (x1 + kFrameFloats - 1) / kFrameFloats;
    const size_t stride = (size_t)(f1 - f0) * kFrameFloats;
    float *x = calloc(stride * (size_t)_channels, sizeof(float));
    int32_t **pcm = calloc((size_t)nch, sizeof(int32_t *));
    for (int c = 0; c < nch; c++) pcm[c] = calloc((size_t)(n1 - n0), sizeof(int32_t));

    // The area may have nothing before the first track or after the last one.
    const int64_t a = MAX(_start + f0, 0), b = _start + f1;
    const int64_t got = [self decodeFrom:a to:b into:x + (a - _start - f0) * kFrameFloats stride:stride];
    const int64_t want = MIN(b, _start + _frames) - MAX(a, _start);
    *missing = got < want;
    if (*missing) NSLog(@"PlayAtmos: SACD: %lld of %lld frames from %.2f s on could not be read or decoded", want - got, want, n0 / (double)kRate);
    static const int to51[6] = { 0, 1, 2, 4, 5 };   // 5.0: no LFE
    dispatch_apply((size_t)_channels, DISPATCH_APPLY_AUTO, ^(size_t ch) {
        int32_t *o = pcm[self->_channels == 5 ? to51[ch] : (int)ch];
        const float *in = x + ch * stride + (x0 - f0 * kFrameFloats);
        dsdToPCM(in, kDecimate, n1 - n0, o);
    });
    free(x);
    return pcm;
}

@end
