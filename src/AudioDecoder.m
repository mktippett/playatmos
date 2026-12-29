#import "AudioDecoder.h"
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <libavutil/intreadwrite.h>
#include <libswresample/swresample.h>

// Laced Matroska frames (mkvmerge TrueHD: ~20 access units per block) carry a timestamp on
// the first frame only.  Decoded audio needs every frame, and takes its timing from the
// decoder, so keepUntimed keeps the rest of a lace that started inside the window.
void takeAudio(AudioWindow *w, const AVPacket *pk, AVRational tb, PktList *out) {
    if (w->done) return;
    int64_t t = pktTime(pk);
    if (t != AV_NOPTS_VALUE) {
        int64_t us = av_rescale_q(t, tb, AV_TIME_BASE_Q);
        w->inside = us >= w->from && us < w->to;
        if (us >= w->to) { w->next = t; w->done = YES; }
    } else if (!w->keepUntimed) return;
    if (w->inside) pl_push(out, av_packet_clone(pk));
}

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

static void indexWavPackNear(AVFormatContext *fmt, NSString *path, AVStream *st, int64_t ts) {
    if (strcmp(fmt->iformat->name, "wv") || ts <= 0 || av_cmp_q(st->time_base, (AVRational){1, st->codecpar->sample_rate})) return;
    const int64_t nearby = 2 * (int64_t)st->codecpar->sample_rate;
    int e = av_index_search_timestamp(st, ts, AVSEEK_FLAG_BACKWARD);
    if (e >= 0 && avformat_index_get_entry(st, e)->timestamp >= ts - nearby) return;   // e.g. playing on
    int fd = open(path.fileSystemRepresentation, O_RDONLY);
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

void seekBefore(AVFormatContext *fmt, NSString *path, int stream, int audio, int64_t ts) {
    if (audio >= 0) indexWavPackNear(fmt, path, fmt->streams[audio], ts);
    if (avformat_seek_file(fmt, stream, INT64_MIN, ts, ts, 0) < 0)
        avformat_seek_file(fmt, stream, INT64_MIN, INT64_MIN, INT64_MIN, 0);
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

// "5.1", also for "5.1(side)": which pair the surrounds are is no news to the listener.
NSString *layoutBrief(const AVChannelLayout *l) {
    if (l->nb_channels == 1) return @"Mono";
    if (l->nb_channels == 2) return @"Stereo";
    char lay[128] = "";
    av_channel_layout_describe(l, lay, sizeof lay);
    if (!strncmp(lay, "quad", 4)) return @"Quad";
    return [[@(lay) componentsSeparatedByString:@"("][0] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
}

BOOL heightLayout(const AVCodecParameters *p, AVChannelLayout *lay) {
    static const enum AVChannel film[12] = {
        AV_CHAN_FRONT_LEFT, AV_CHAN_FRONT_RIGHT, AV_CHAN_FRONT_CENTER, AV_CHAN_LOW_FREQUENCY, AV_CHAN_SIDE_LEFT, AV_CHAN_SIDE_RIGHT,
        AV_CHAN_BACK_LEFT, AV_CHAN_BACK_RIGHT, AV_CHAN_TOP_FRONT_LEFT, AV_CHAN_TOP_FRONT_RIGHT, AV_CHAN_TOP_BACK_LEFT, AV_CHAN_TOP_BACK_RIGHT };
    const AVChannelLayout l714 = AV_CHANNEL_LAYOUT_7POINT1POINT4_BACK;
    const uint64_t tops = AV_CH_TOP_FRONT_LEFT | AV_CH_TOP_FRONT_RIGHT | AV_CH_TOP_BACK_LEFT | AV_CH_TOP_BACK_RIGHT;
    const AVChannelLayout *in = &p->ch_layout;
    if (av_channel_layout_compare(in, &l714) == 0) return av_channel_layout_copy(lay, &l714) >= 0;
    const int n = in->nb_channels;
    const BOOL unlabeled = in->order == AV_CHANNEL_ORDER_UNSPEC;
    // 5.1.4 may have its surrounds labeled as sides or as backs.
    const BOOL is514 = in->order == AV_CHANNEL_ORDER_NATIVE && (in->u.mask == (AV_CH_LAYOUT_5POINT1 | tops) || in->u.mask == (AV_CH_LAYOUT_5POINT1_BACK | tops));
    if (!(unlabeled && (n == 12 || n == 10)) && !is514) return NO;
    if (av_channel_layout_custom_init(lay, n) < 0) return NO;
    for (int i = 0; i < n; i++) lay->u.map[i].id = film[n == 10 && i > 5 ? i + 2 : i];
    return YES;
}

void freePCM(int32_t **pcm, int nch) {
    for (int c = 0; pcm && c < nch; c++) free(pcm[c]);
    free(pcm);
}

static int cmpDouble(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return x < y ? -1 : x > y;
}

@implementation AudioDecoder {
    const AVStream *_st;
    AVCodecContext *_dec;
    AVChannelLayout _out;
    AVChannelLayout _heights;   // of a source with height channels, else empty
    int _phase[16], _nPhase;    // see placeFrames
}

+ (instancetype)decoderForStream:(const AVStream *)st as714:(BOOL)as714 rearQuad:(BOOL)rearQuad message:(NSString **)message {
    AudioDecoder *d = [[AudioDecoder alloc] init];
    AVCodecParameters *p = st->codecpar;
    const AVCodec *dc = avcodec_find_decoder(p->codec_id);
    if (!dc) { *message = @"No decoder for the audio track."; return nil; }
    d->_st = st;
    d->_dec = avcodec_alloc_context3(dc);
    avcodec_parameters_to_context(d->_dec, p);
    d->_dec->pkt_timebase = st->time_base;
    if (avcodec_open2(d->_dec, dc, NULL) < 0) { *message = @"Could not open the audio decoder."; return nil; }
    d->_rate = p->sample_rate;
    // Stereo/mono stay as they are; anything else becomes 5.1 (7.1 rears folded
    // into the side surrounds).  ALAC's 8-channel layout is "7.1 wide" (front
    // Lc/Rc), so true 7.1 cannot be carried.  The DRP path outputs 7.1.4.
    // So does a source with height channels, channel for channel.  In 5.1 the back pair of quad plays from the
    // side speakers, where there are any; as quad in PCM, from the rear ones.
    const AVChannelLayout l714 = AV_CHANNEL_LAYOUT_7POINT1POINT4_BACK;
    d->_is714 = heightLayout(p, &d->_heights) || as714;
    const AVChannelLayout *in = &p->ch_layout;
    d->_isQuad = rearQuad && !d->_is714 && in->order == AV_CHANNEL_ORDER_NATIVE && (in->u.mask == AV_CH_LAYOUT_QUAD || in->u.mask == AV_CH_LAYOUT_2_2);
    if (d->_is714) d->_out = l714;
    else if (d->_isQuad) d->_out = (AVChannelLayout)AV_CHANNEL_LAYOUT_QUAD;
    else if (p->ch_layout.nb_channels <= 2) av_channel_layout_default(&d->_out, p->ch_layout.nb_channels);
    else d->_out = (AVChannelLayout)AV_CHANNEL_LAYOUT_5POINT1_BACK;
    return d;
}

- (void)dealloc {
    if (_dec) avcodec_free_context(&_dec);
    av_channel_layout_uninit(&_out);
    av_channel_layout_uninit(&_heights);
}

- (const AVChannelLayout *)layout { return &_out; }
- (BOOL)isPCM { return _is714 || _isQuad; }
- (BOOL)hasSameOutputAs:(AudioDecoder *)o { return _rate == o->_rate && av_channel_layout_compare(&_out, &o->_out) == 0; }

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
    AVCodecParameters *cp = _st->codecpar;
    if (cp->codec_id != AV_CODEC_ID_TRUEHD && cp->codec_id != AV_CODEC_ID_MLP) return NULL;
    int au = cp->frame_size > 0 ? cp->frame_size : 40;
    int64_t st0 = _st->start_time;
    if (st0 == AV_NOPTS_VALUE) st0 = 0;
    AVRational str = (AVRational){1, (int)sr};
    int64_t base = av_rescale_q(st0, _st->time_base, str);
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
                double r = av_rescale_q(t - st0, _st->time_base, str) / (double)au - c;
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

// One decoded frame in the output layout, planar (channel c at pcm + c * n).
typedef struct { int32_t *pcm; int n; int64_t t, pos; } Decoded;   // t: stream time base; pos: samples

// Positions of decoded frames whose times come from the container.  Frames follow each other
// without a break, and timestamps are often rounded to 1 ms, so one position is fitted to all
// timestamps of a run.  A timestamp far off the fit, confirmed by the next one, is a gap (or a
// jump back) and starts a new run.  Frames before the first timestamp get none.
- (void)placeFrames:(Decoded *)f count:(int)n {
    const int64_t st0 = _st->start_time != AV_NOPTS_VALUE ? _st->start_time : 0;
    const AVRational str = (AVRational){1, _rate};
    const double tick = av_q2d(_st->time_base) * _rate;
    // Sample-exact timestamps (WAV, WavPack, FLAC files) are used as they are:
    // a seek in a WAV lands between multiples of its packet size.
    const BOOL exact = av_cmp_q(_st->time_base, str) == 0;
    // What counts as a gap.  Some DTS films have timestamps that wander by up to 60 ms and come back,
    // over sound without a break: following those would cut pieces out and put silence in.
    const double off = exact ? 0.008 * _rate : MAX(0.1 * _rate, 2 * tick);
    double *dev = malloc(sizeof(double) * MAX(n, 1));   // where each timestamp puts the run's start
    const int64_t base = av_rescale_q(st0, _st->time_base, str);
#define AT(j) ((f[j].t - st0) * tick)
    int i = 0;
    while (i < n && f[i].t == AV_NOPTS_VALUE) i++;
    while (i < n) {
        double sum = 0, first = AT(i); int nts = 0, end = i; int64_t c = 0;
        BOOL even = YES;   // all frames but the last have the same size
        for (int j = i; j < n; j++) {
            if (f[j].t != AV_NOPTS_VALUE) {
                double q = AT(j) - c;
                if (nts && fabs(q - sum / nts) > off) {
                    int k = j + 1; int64_t c2 = c + f[j].n;
                    while (k < n && f[k].t == AV_NOPTS_VALUE) c2 += f[k++].n;
                    if (k < n && fabs(AT(k) - c2 - q) <= off) break;   // else a single bad timestamp
                } else { sum += q; dev[nts++] = q; }
            }
            if (j > i && f[j - 1].n != f[i].n) even = NO;
            c += f[j].n;
            end = j + 1;
        }
        qsort(dev, nts, sizeof(double), cmpDouble);
        const double mid = (dev[(nts - 1) / 2] + dev[nts / 2]) / 2, spread = dev[nts - 1] - dev[0];
        int64_t rel = llround(exact ? first : mid);
        if (!exact && even && f[i].n > 0) {
            // Frames of one size: on the frame grid that starts with the stream, so that every segment
            // gets the same positions.  After a gap the grid is shifted; the shift found first is
            // used from then on.
            const int size = f[i].n; const double tol = MAX(MAX(0.0015 * _rate, tick), spread / 2);
            int k = 0; int64_t g = 0; double x = mid;
            for (; k <= _nPhase; k++) {   // shift 0 first
                int ph = k ? _phase[k - 1] : 0;
                g = llround((x - ph) / size) * size + ph;
                if (fabs(x - g) <= tol) break;
            }
            if (k <= _nPhase) rel = g;
            else if (_nPhase < 16) _phase[_nPhase++] = (int)(((rel % size) + size) % size);
        }
        for (int64_t at = base + rel; i < end; i++) { f[i].pos = at; at += f[i].n; }
    }
#undef AT
    free(dev);
}

// Decode `raw` to 32-bit planar samples in the output layout, exactly [n0, n1) of the
// source's own timeline (fewer at its end; gaps are padded with silence). NULL on failure.
- (int32_t **)decode:(PktList *)raw eof:(BOOL)eof from:(int64_t)n0 to:(int64_t)n1 count:(size_t *)count {
    const int nch = _out.nb_channels;
    // Channels go to the ALAC encoder in FFmpeg's native 5.1 order (FL FR FC LFE BL BR);
    // the encoder and Apple's decoder handle ALAC's own ordering.  (Verified against
    // FFmpeg's decode of the source; an earlier reorder here compensated for a test
    // file whose front channels had been rotated by FFmpeg's encoder.)
    SwrContext *swr = NULL;
    // What swr was set up for.  A stream can change it midway (DTS-HD with a damaged extension
    // decodes its core only, in another sample format), and swr reads frames blindly.
    int inFmt = -1, inRate = 0; AVChannelLayout inLay = {0};
    Decoded *f = NULL; int nf = 0, cap = 0;
    avcodec_flush_buffers(_dec);
    AVFrame *fr = av_frame_alloc();
    // TrueHD/MLP: one frame per packet once the decoder has synced, so a frame's position is that
    // of the packet just sent (the decoder's own timestamp is a guess when that packet is inside a lace).
    int64_t *auPos = [self accessUnitPositions:raw rate:_rate];
    for (int i = 0; i <= raw->n; i++) {
        if (i < raw->n) { if (avcodec_send_packet(_dec, raw->p[i]) < 0) continue; }
        else if (eof) avcodec_send_packet(_dec, NULL);
        else break;
        while (avcodec_receive_frame(_dec, fr) >= 0) {
            const AVChannelLayout *lay = &fr->ch_layout;
            if (lay->order == AV_CHANNEL_ORDER_UNSPEC && lay->nb_channels == _dec->ch_layout.nb_channels) lay = &_dec->ch_layout;
            if (_heights.nb_channels && lay->nb_channels == _heights.nb_channels) lay = &_heights;
            if (!swr || fr->format != inFmt || fr->sample_rate != inRate || av_channel_layout_compare(lay, &inLay)) {
                swr_free(&swr);
                swr_alloc_set_opts2(&swr, &_out, AV_SAMPLE_FMT_S32P, _rate, lay, fr->format, fr->sample_rate, 0, NULL);
                if (swr && lay->nb_channels > 2 && lay->order != AV_CHANNEL_ORDER_UNSPEC) {
                    double *mx = calloc((size_t)nch * lay->nb_channels, sizeof(double));
                    buildMatrix(lay, &_out, mx);
                    swr_set_matrix(swr, mx, lay->nb_channels);
                    free(mx);
                }
                if (!swr || swr_init(swr) < 0) { swr_free(&swr); av_frame_unref(fr); continue; }
                inFmt = fr->format; inRate = fr->sample_rate; av_channel_layout_copy(&inLay, lay);
            }
            int room = swr_get_out_samples(swr, fr->nb_samples);
            int32_t *x = malloc(sizeof(int32_t) * (size_t)MAX(1, room) * nch), *pl[16] = {0};
            for (int c = 0; c < nch; c++) pl[c] = x + (size_t)c * MAX(1, room);
            int got = swr_convert(swr, (uint8_t **)pl, room, (const uint8_t **)fr->extended_data, fr->nb_samples);
            if (got <= 0) { free(x); av_frame_unref(fr); continue; }
            for (int c = 1; c < nch; c++) memmove(x + (size_t)c * got, pl[c], sizeof(int32_t) * got);
            if (nf == cap) { cap = cap ? cap * 2 : 1024; f = realloc(f, sizeof(Decoded) * cap); }
            f[nf++] = (Decoded){ x, got, fr->best_effort_timestamp, auPos && i < raw->n ? auPos[i] : AV_NOPTS_VALUE };
            av_frame_unref(fr);
        }
    }
    const BOOL counted = auPos != NULL;
    free(auPos);
    swr_free(&swr);
    av_channel_layout_uninit(&inLay);
    av_frame_free(&fr);
    if (!counted) [self placeFrames:f count:nf];
    else for (int i = 1; i < nf; i++) if (f[i].pos == AV_NOPTS_VALUE && f[i - 1].pos != AV_NOPTS_VALUE) f[i].pos = f[i - 1].pos + f[i - 1].n;

    size_t have = 0, room = 0;
    int64_t skew = 0;   // damaged timestamps, up to hours ahead: such a jump is left out
    int32_t **pcm = calloc(nch, sizeof(int32_t *));
    for (int i = 0; i < nf; i++) {
        if (f[i].pos != AV_NOPTS_VALUE) {
            // Samples [a, b) of the frame are wanted: not before n0, not twice, not past n1.
            if (n1 == INT64_MAX && f[i].pos - skew - n0 - (int64_t)have > 60LL * _rate) skew = f[i].pos - n0 - (int64_t)have;
            f[i].pos -= skew;
            int64_t at = n0 + (int64_t)have, a = MAX(0, at - f[i].pos), b = n1 == INT64_MAX ? f[i].n : MIN(f[i].n, n1 - f[i].pos);
            if (a < b) {
                size_t gap = (size_t)(f[i].pos + a - at), need = have + gap + (size_t)(b - a);   // gap: silence
                if (need > room) { room = MAX(need, room * 2); for (int c = 0; c < nch; c++) pcm[c] = realloc(pcm[c], room * 4); }
                for (int c = 0; c < nch; c++) {
                    memset(pcm[c] + have, 0, gap * 4);
                    memcpy(pcm[c] + have + gap, f[i].pcm + (size_t)c * f[i].n + a, (size_t)(b - a) * 4);
                }
                have = need;
            }
        }
        free(f[i].pcm);
    }
    free(f);
    *count = have;
    return pcm;
}

@end
