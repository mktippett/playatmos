#import "DSD.h"
#include <fcntl.h>
#include <libavcodec/avcodec.h>
#include <libavutil/intreadwrite.h>
#include <stdatomic.h>
#include <unistd.h>

// --- Filter ------------------------------------------------------------------

// Low-pass for the step to 88.2 kHz: flat to 28 kHz, nothing left from 44.1 kHz on (Kaiser window).
// FFmpeg's own filter before it is flat there, and passes the noise that DSD has above the audible range.
static const double *decimator(int dec) {
    static double *made[33];
    static dispatch_once_t once[33];
    dispatch_once(&once[dec], ^{
        const int half = dsdReach(dec), taps = 2 * half + 1;
        double *h = malloc(sizeof(double) * (size_t)taps);
        const double fc = 36050.0 / (88200 * dec), beta = 14;
        double sum = 0;
        double (^i0)(double) = ^double(double x) { double s = 1, t = 1; for (int k = 1; k < 60; k++) { t *= x / (2 * k); s += t * t; } return s; };
        for (int k = 0; k < taps; k++) {
            const double t = k - half, r = t / (half + 1);
            h[k] = (k == half ? 2 * fc : sin(2 * M_PI * fc * t) / (M_PI * t)) * i0(beta * sqrt(1 - r * r)) / i0(beta);
            sum += h[k];
        }
        for (int k = 0; k < taps; k++) h[k] /= sum;
        made[dec] = h;
    });
    return made[dec];
}

// The same operations for every sample, so segments agree on it wherever they start.
static double filtered(const float *x, const double *h, int taps) {
#pragma clang fp reassociate(on) contract(fast)
    double s = 0;
    for (int k = 0; k < taps; k++) s += (double)x[k] * h[k];
    return s;
}

void dsdToPCM(const float *in, int dec, int64_t n, int32_t *out) {
    const double *h = decimator(dec);
    const int taps = 2 * dsdReach(dec) + 1;
    for (int64_t i = 0; i < n; i++) {
        const double v = filtered(in + i * dec, h, taps) * 8388608.0;
        out[i] = (int32_t)lrint(MAX(-8388608.0, MIN(8388607.0, v))) * 256;
    }
}

// --- .dsf files ----------------------------------------------------------------
// A header of fixed size, then the bits: a block of 4096 bytes for each channel in turn.

enum { kHeader = 92, kBlock = 4096, kDecoders = 4, kWarmup = 64 };

BOOL isDSF(NSString *path) { return [path.pathExtension.lowercaseString isEqualToString:@"dsf"]; }
int dsdMultiple(int bitRate) { return bitRate / (bitRate % 44100 ? 48000 : 44100); }
int dsdRate(int bitRate) { return bitRate % 44100 ? 96000 : 88200; }
static int decimation(int bitRate) { return bitRate / 8 / dsdRate(bitRate); }
int64_t dsdSamples(int bitRate, int64_t bytes) { return bytes / decimation(bitRate); }

// All of it, or NO.  A failed read is tried again once, as the file may be on a network share.
static BOOL readAt(int fd, uint8_t *buf, size_t want, int64_t at) {
    for (int try = 0; try < 2; try++) {
        if (try) usleep(250000);
        size_t have = 0; ssize_t r = 0;
        while (have < want && (r = pread(fd, buf + have, want - have, at + (off_t)have)) > 0) have += (size_t)r;
        if (have == want) return YES;
        if (r == 0) return NO;   // the end of the file
    }
    return NO;
}

BOOL readDSF(NSString *path, DSFInfo *o) {
    static const int channelsOf[8] = { 0, 1, 2, 3, 4, 4, 5, 6 };
    memset(o, 0, sizeof *o);
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return NO;
    uint8_t h[kHeader];
    const BOOL ok = readAt(fd, h, sizeof h, 0);
    close(fd);
    if (!ok || memcmp(h, "DSD ", 4) || memcmp(h + 28, "fmt ", 4) || AV_RL64(h + 32) != 52 || AV_RL32(h + 44) || memcmp(h + 80, "data", 4)) return NO;
    const uint32_t type = AV_RL32(h + 48), channels = AV_RL32(h + 52), rate = AV_RL32(h + 56), bits = AV_RL32(h + 60);
    const uint64_t length = AV_RL64(h + 64), data = AV_RL64(h + 84);
    if (type < 1 || type > 7 || channels != (uint32_t)channelsOf[type] || (bits != 1 && bits != 8) || AV_RL32(h + 72) != kBlock) return NO;
    BOOL known = NO;
    for (uint32_t m = 64; m <= 512; m *= 2) known |= rate == m * 44100 || rate == m * 48000;
    if (!known || data < 12 || data > INT64_MAX / 2) return NO;
    // The last blocks are filled up with zeros, which are not sound; the length says where it ends.
    const int64_t bytes = (int64_t)MIN(length / 8, (data - 12) / channels);
    if (bytes / decimation((int)rate) < 1) return NO;
    *o = (DSFInfo){ .channels = (int)channels, .type = (int)type, .bitRate = (int)rate, .bytes = bytes, .msb = bits == 8 };
    return YES;
}

void dsfDescribe(AVFormatContext *f, const DSFInfo *o) {
    // Not FFmpeg's layouts: it takes the fourth channel of type 5 for a back center.
    const AVChannelLayout lay[8] = { {0}, AV_CHANNEL_LAYOUT_MONO, AV_CHANNEL_LAYOUT_STEREO, AV_CHANNEL_LAYOUT_SURROUND, AV_CHANNEL_LAYOUT_QUAD,
                                     AV_CHANNEL_LAYOUT_3POINT1, AV_CHANNEL_LAYOUT_5POINT0_BACK, AV_CHANNEL_LAYOUT_5POINT1_BACK };
    for (unsigned i = 0; i < f->nb_streams; i++) {
        AVStream *st = f->streams[i];
        if (st->codecpar->codec_type != AVMEDIA_TYPE_AUDIO) continue;
        st->codecpar->sample_rate = dsdRate(o->bitRate);
        av_channel_layout_copy(&st->codecpar->ch_layout, &lay[o->type]);
        st->time_base = (AVRational){1, dsdRate(o->bitRate)};
        st->start_time = 0;
        st->duration = dsdSamples(o->bitRate, o->bytes);
        f->duration = av_rescale(st->duration, AV_TIME_BASE, dsdRate(o->bitRate));
        f->start_time = 0;
        f->bit_rate = (int64_t)o->bitRate * o->channels;
    }
}

@implementation DSDStream {
    NSArray<NSString *> *_paths;
    NSData *_infos;
    int _channels, _type, _dec;
    BOOL _msb;
    int64_t _bytes;
    AVCodecContext *_codec[kDecoders];
}

- (instancetype)initWithPaths:(NSArray<NSString *> *)paths infos:(const DSFInfo *)infos {
    if (!(self = [super init]) || !paths.count) return nil;
    _paths = [paths copy];
    _infos = [NSData dataWithBytes:infos length:sizeof(DSFInfo) * paths.count];
    _channels = infos->channels; _type = infos->type;
    _dec = decimation(infos->bitRate); _rate = dsdRate(infos->bitRate);
    for (NSUInteger i = 0; i < paths.count; i++) _bytes += infos[i].bytes;
    _samples = _bytes / _dec;
    const AVCodec *c = avcodec_find_decoder(AV_CODEC_ID_DSD_MSBF_PLANAR);
    if (!c) return nil;
    for (int i = 0; i < kDecoders; i++) {
        AVCodecContext *x = _codec[i] = avcodec_alloc_context3(c);
        x->sample_rate = infos->bitRate / 8;
        av_channel_layout_default(&x->ch_layout, _channels);
        if (avcodec_open2(x, c, NULL) < 0) return nil;
    }
    return self;
}

- (void)dealloc { for (int i = 0; i < kDecoders; i++) avcodec_free_context(&_codec[i]); }

static uint8_t reversed(uint8_t b) {
    b = (uint8_t)(b >> 4 | b << 4); b = (uint8_t)((b & 0xcc) >> 2 | (b & 0x33) << 2);
    return (uint8_t)((b & 0xaa) >> 1 | (b & 0x55) << 1);
}

// Bytes [a, b) of file i, first bit highest; channel c goes to out + c * stride.
- (BOOL)readFile:(NSUInteger)i from:(int64_t)a to:(int64_t)b into:(uint8_t *)out stride:(size_t)stride {
    int fd = open(_paths[i].fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return NO;
    const BOOL msb = ((const DSFInfo *)_infos.bytes)[i].msb;
    const int64_t first = a / kBlock, count = (b - 1) / kBlock - first + 1, group = (int64_t)kBlock * _channels;
    enum { kAtOnce = 64 };   // block groups
    __block atomic_bool ok = YES;
    atomic_bool *okp = &ok;
    // Several reads at once: on a share most of the time is waiting.
    dispatch_apply((size_t)((count + kAtOnce - 1) / kAtOnce), DISPATCH_APPLY_AUTO, ^(size_t part) {
        const int64_t g0 = first + (int64_t)part * kAtOnce, g1 = MIN(first + count, g0 + kAtOnce);
        uint8_t *buf = malloc((size_t)((g1 - g0) * group));
        // Only up to the last byte wanted: a file may end within its last block.
        const int64_t last = MIN(b, g1 * kBlock) - 1;
        const size_t want = (size_t)((last / kBlock - g0) * group + (self->_channels - 1) * kBlock + last % kBlock + 1);
        if (!readAt(fd, buf, want, kHeader + g0 * group)) atomic_store(okp, NO);
        else for (int64_t g = g0; g < g1; g++) {
            const int64_t p = MAX(a, g * kBlock), q = MIN(b, (g + 1) * kBlock);
            for (int c = 0; c < self->_channels; c++) {
                const uint8_t *s = buf + (g - g0) * group + c * kBlock + (p - g * kBlock);
                uint8_t *d = out + (size_t)c * stride + (p - a);
                if (msb) memcpy(d, s, (size_t)(q - p));
                else for (int64_t k = 0; k < q - p; k++) d[k] = reversed(s[k]);
            }
        }
        free(buf);
    });
    close(fd);
    return atomic_load(okp);
}

// n bytes of each channel to floats, both planar; kWarmup more bytes lie before them, as FFmpeg's filter looks back.
- (BOOL)decode:(const uint8_t *)in stride:(size_t)stride count:(size_t)n with:(AVCodecContext *)x to:(float *)out stride:(size_t)outStride {
    const size_t all = n + kWarmup;
    AVPacket *pk = av_packet_alloc();
    AVFrame *fr = av_frame_alloc();
    BOOL ok = NO;
    if (av_new_packet(pk, (int)(all * (size_t)_channels)) >= 0) {
        for (int c = 0; c < _channels; c++) memcpy(pk->data + (size_t)c * all, in + (size_t)c * stride - kWarmup, all);
        ok = avcodec_send_packet(x, pk) >= 0 && avcodec_receive_frame(x, fr) >= 0 && fr->nb_samples == (int)all
            && fr->format == AV_SAMPLE_FMT_FLTP && fr->ch_layout.nb_channels == _channels;
    }
    for (int c = 0; ok && c < _channels; c++) memcpy(out + (size_t)c * outStride, (const float *)fr->extended_data[c] + kWarmup, n * sizeof(float));
    av_frame_free(&fr);
    av_packet_free(&pk);
    return ok;
}

- (int32_t **)pcmFrom:(int64_t)n0 to:(int64_t)n1 layout:(const AVChannelLayout *)layout missing:(BOOL *)missing {
    if (n1 <= n0 || n0 < 0) return NULL;
    const int nch = layout->nb_channels;
    // Positions in FFmpeg's samples, one for each byte, counted from the start of the first file.
    const int64_t x0 = n0 * _dec + kDSDDelay - dsdReach(_dec), x1 = (n1 - 1) * _dec + kDSDDelay + dsdReach(_dec) + 1;
    const int64_t b0 = x0 - kWarmup;
    const size_t stride = (size_t)(x1 - b0), n = (size_t)(x1 - x0);
    uint8_t *bits = malloc(stride * (size_t)_channels);
    memset(bits, 0x69, stride * (size_t)_channels);   // silence: as many ones as zeros
    BOOL ok = YES;
    int64_t at = 0;
    const DSFInfo *f = _infos.bytes;
    for (NSUInteger i = 0; i < _paths.count; at += f[i++].bytes) {
        const int64_t a = MAX(b0, at), b = MIN(x1, at + f[i].bytes);
        if (a >= b || [self readFile:i from:a - at to:b - at into:bits + (a - b0) stride:stride]) continue;
        ok = NO;
        NSLog(@"PlayAtmos: %@: some of the sound from %.2f s on could not be read", _paths[i].lastPathComponent, (a - at) / (double)_dec / _rate);
    }

    float *x = calloc(n * (size_t)_channels, sizeof(float));
    const size_t each = (n + kDecoders - 1) / kDecoders;
    __block atomic_bool decoded = YES;
    atomic_bool *decodedp = &decoded;
    dispatch_apply(kDecoders, DISPATCH_APPLY_AUTO, ^(size_t i) {
        const size_t a = MIN(n, i * each), b = MIN(n, a + each);
        if (b > a && ![self decode:bits + kWarmup + a stride:stride count:b - a with:self->_codec[i] to:x + a stride:n]) atomic_store(decodedp, NO);
    });
    free(bits);
    if (!atomic_load(decodedp)) { ok = NO; NSLog(@"PlayAtmos: DSD from %.2f s on could not be decoded", n0 / (double)_rate); }
    *missing = !ok;

    // As dsfDescribe has them.
    static const enum AVChannel L = AV_CHAN_FRONT_LEFT, R = AV_CHAN_FRONT_RIGHT, C = AV_CHAN_FRONT_CENTER, S = AV_CHAN_LOW_FREQUENCY, BL = AV_CHAN_BACK_LEFT, BR = AV_CHAN_BACK_RIGHT;
    const enum AVChannel speakers[8][6] = { {L}, {C}, {L, R}, {L, R, C}, {L, R, BL, BR}, {L, R, C, S}, {L, R, C, BL, BR}, {L, R, C, S, BL, BR} };
    int32_t **pcm = calloc((size_t)nch, sizeof(int32_t *));
    for (int c = 0; c < nch; c++) pcm[c] = calloc((size_t)(n1 - n0), sizeof(int32_t));
    int to[6];
    for (int c = 0; c < _channels; c++) to[c] = av_channel_layout_index_from_channel(layout, speakers[_type][c]);
    const int *top = to;
    dispatch_apply((size_t)_channels, DISPATCH_APPLY_AUTO, ^(size_t c) {
        if (top[c] >= 0) dsdToPCM(x + c * n, self->_dec, n1 - n0, pcm[top[c]]);
    });
    free(x);
    return pcm;
}

@end
