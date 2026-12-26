#import "Films.h"
#import "FileInfo.h"
#import "Packets.h"
#include <libavcodec/avcodec.h>
#include <libavutil/dovi_meta.h>
#include <libavutil/time.h>
#include <libswscale/swscale.h>

BOOL isFilmFile(NSString *name) {
    static NSSet *exts;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ exts = [NSSet setWithArray:@[@"mkv", @"mp4", @"m4v", @"avi", @"m2ts", @"ts", @"mov", @"webm"]]; });
    return [exts containsObject:name.pathExtension.lowercaseString];
}

static NSRange find(NSString *s, NSString *re) { return [s rangeOfString:re options:NSRegularExpressionSearch | NSCaseInsensitiveSearch]; }

static NSString *parseName(NSString *n, NSString **year);

BOOL isFilmExtra(NSString *name, long long bytes) {
    NSString *n = name.stringByDeletingPathExtension, *year;
    const BOOL small = bytes < 300LL << 20;
    if (find(n, @"^(extras?|trailers?|featurettes?)([ ._-]|$)").location != NSNotFound) {
        parseName(n, &year);
        return small || !year;   // else a film whose title begins like that: "Extra Hours 2019"
    }
    return small && find(n, @"(^|[^a-z])sample|sample([^a-z]|$)").location != NSNotFound;
}

static NSString *capitals(NSString *t) {
    NSSet *small = [NSSet setWithArray:@[@"a", @"an", @"and", @"as", @"at", @"by", @"for", @"from", @"in", @"into", @"of", @"on", @"or", @"the", @"to", @"with"]];
    NSMutableArray *w = [NSMutableArray array];
    for (NSString *x in [t componentsSeparatedByString:@" "])
        [w addObject:!x.length || (w.count && [small containsObject:x]) ? x : [[x substringToIndex:1].uppercaseString stringByAppendingString:[x substringFromIndex:1]]];
    return [w componentsJoinedByString:@" "];
}

// Title and year of one name.  Without a year the title ends where the release details begin.
static NSString *parseName(NSString *n, NSString **year) {
    *year = nil;
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"(?<![0-9])(19|20)[0-9]{2}(?![0-9]|p\\b)" options:0 error:nil];
    NSRange cut = find(n, @"(?<![a-z0-9])(2160p|1080[pi]|720p|480p|576p|blu-?ray|bdrip|brrip|dvdrip|web-?dl|webrip|hdtv|remux|x26[45]|h\\.?26[45]|xvid)(?![a-z])");
    NSUInteger end = cut.location == NSNotFound || cut.location == 0 ? n.length : cut.location;
    // The last one before the details: "Blue Train 2049 2017", "2001 A Moon Voyage 1968".
    NSTextCheckingResult *y = nil;
    for (NSTextCheckingResult *m in [re matchesInString:n options:0 range:NSMakeRange(0, end)]) if (m.range.location > 0) y = m;
    if (!y) for (NSTextCheckingResult *m in [re matchesInString:n options:0 range:NSMakeRange(end, n.length - end)]) { y = m; break; }   // "1080p.2004"
    if (y) { *year = [n substringWithRange:y.range]; end = MIN(end, y.range.location); }
    NSString *t = [n substringToIndex:end];
    if ([t rangeOfString:@" "].location == NSNotFound || find(t, @"[a-z]\\.[a-z]").location != NSNotFound)
        t = [t stringByReplacingOccurrencesOfString:@"." withString:@" "];
    t = [t stringByReplacingOccurrencesOfString:@"_" withString:@" "];
    t = [t stringByReplacingOccurrencesOfString:@" +" withString:@" " options:NSRegularExpressionSearch range:NSMakeRange(0, t.length)];
    NSCharacterSet *edge = [NSCharacterSet characterSetWithCharactersInString:@" .-([{,"];
    t = [t stringByTrimmingCharactersInSet:edge];
    NSRange ed = [t rangeOfString:@" (CC|DC|PROPER|REPACK|REMASTERED|UNRATED|EXTENDED|LIMITED)$" options:NSRegularExpressionSearch];
    if (ed.location != NSNotFound && ed.location > 0) t = [[t substringToIndex:ed.location] stringByTrimmingCharactersInSet:edge];
    if ([t isEqualToString:t.lowercaseString]) t = capitals(t);
    // "The.Pier.1969.part.2": the title is cut before that.
    NSRange part = find(n, @"(?<![a-z])(part|cd|disc)[ ._-]?[1-9](?![0-9a-z])");
    if (y && part.location != NSNotFound && part.location > end)
        t = [t stringByAppendingFormat:@", Part %@", [[n substringWithRange:part] substringFromIndex:part.length - 1]];
    return t;
}

NSString *filmTitle(NSString *path, BOOL alone, NSString **year) {
    NSString *t = parseName(path.lastPathComponent.stringByDeletingPathExtension, year);
    if (!*year && alone) {
        NSString *fy, *ft = parseName(path.stringByDeletingLastPathComponent.lastPathComponent, &fy);
        if (fy && ft.length) { *year = fy; return ft; }
    }
    return t.length ? t : path.lastPathComponent.stringByDeletingPathExtension;
}

NSString *posterFor(NSString *film, NSArray<NSString *> *images) {
    NSString *stem = film.lastPathComponent.stringByDeletingPathExtension.lowercaseString, *best = nil;
    int bestScore = 0;
    for (NSString *im in [images sortedArrayUsingSelector:@selector(localizedStandardCompare:)]) {
        NSString *n = im.stringByDeletingPathExtension.lowercaseString;
        int score = [n isEqualToString:stem] ? 5 : [@[@"poster", @"cover", @"folder", @"front"] containsObject:n] ? 4
                  : [n containsString:@"poster"] ? ([n containsString:@"textless"] ? 2 : 3) : n.length >= 5 && [stem hasPrefix:n] ? 1 : 0;
        if (score > bestScore) { bestScore = score; best = im; }
    }
    return best;
}

// ---------------------------------------------------------------------------
@implementation Film

typedef struct { int64_t deadline; } Patience;
static int impatient(void *p) { int64_t d = ((Patience *)p)->deadline; return d && av_gettime_relative() > d; }

+ (instancetype)filmWithPath:(NSString *)path still:(BOOL)still {
    AVFormatContext *f = avformat_alloc_context();
    if (!f) return nil;
    // A file that hardly answers must not hold up the others.
    Patience wait = { av_gettime_relative() + 60 * 1000000LL };
    f->interrupt_callback = (AVIOInterruptCB){ impatient, &wait };
    if (avformat_open_input(&f, path.fileSystemRepresentation, NULL, NULL) < 0) return nil;
    Film *r = nil;
    int v = -1;
    if (avformat_find_stream_info(f, NULL) >= 0)
        for (unsigned i = 0; i < f->nb_streams && v < 0; i++)
            if (f->streams[i]->codecpar->codec_type == AVMEDIA_TYPE_VIDEO && !(f->streams[i]->disposition & AV_DISPOSITION_ATTACHED_PIC)) v = (int)i;
    if (v >= 0) {
        r = [Film new];
        r->_duration = f->duration > 0 ? f->duration / (double)AV_TIME_BASE : 0;
        NSMutableArray *fmt = [NSMutableArray array];
        if (f->streams[v]->codecpar->width > 3000) [fmt addObject:@"4K"];
        for (unsigned i = 0; i < f->nb_streams; i++) {
            const AVCodecParameters *p = f->streams[i]->codecpar;
            if (isAtmosTrueHD(p) || (p->codec_id == AV_CODEC_ID_EAC3 && p->profile == AV_PROFILE_EAC3_DDP_ATMOS)) { [fmt addObject:@"Atmos"]; break; }
        }
        r->_format = [fmt componentsJoinedByString:@" · "];
        r->_cover = [[FileTags alloc] initWithFormat:f path:@""].coverArt;   // no path: only what is embedded
        if (still && !r->_cover) {
            wait.deadline = av_gettime_relative() + 40 * 1000000LL;
            [r findStill:f stream:v];
            r->_incomplete = !r->_still && (impatient(&wait) || (f->pb && f->pb->error < 0));
        }
    }
    avformat_close_input(&f);
    return r;
}
- (void)dealloc { CGImageRelease(_still); }

// The first keyframe that isn't (nearly) black or empty, at a few places past the opening titles.
- (void)findStill:(AVFormatContext *)f stream:(int)v {
    AVStream *st = f->streams[v];
    const AVCodec *c = avcodec_find_decoder(st->codecpar->codec_id);
    AVCodecContext *d = c ? avcodec_alloc_context3(c) : NULL;
    if (!d) return;
    avcodec_parameters_to_context(d, st->codecpar);
    d->thread_count = 2;
    d->skip_frame = AVDISCARD_NONKEY;
    for (unsigned i = 0; i < f->nb_streams; i++) if ((int)i != v) f->streams[i]->discard = AVDISCARD_ALL;
    AVPacket *pk = av_packet_alloc();
    AVFrame *fr = av_frame_alloc();
    double best = 0;
    const double places[] = { 0.2, 0.33, 0.45, 0.6 };
    if (avcodec_open2(d, c, NULL) >= 0)
        for (int i = 0; i < 4 && best < 28; i++) {
            if (av_seek_frame(f, -1, (int64_t)(_duration * places[i] * AV_TIME_BASE), AVSEEK_FLAG_BACKWARD) < 0) continue;
            avcodec_flush_buffers(d);
            BOOL got = NO;
            for (int n = 0; n < 1500 && !got && av_read_frame(f, pk) >= 0; n++) {
                if (pk->stream_index == v) { avcodec_send_packet(d, pk); got = avcodec_receive_frame(d, fr) >= 0; }
                av_packet_unref(pk);
            }
            if (!got) { avcodec_send_packet(d, NULL); got = avcodec_receive_frame(d, fr) >= 0; }
            if (!got) continue;
            double detail = 0;
            CGImageRef im = createPicture(fr, st, &detail);
            if (im && (!_still || detail > best)) { CGImageRelease(_still); _still = im; best = detail; } else CGImageRelease(im);
            av_frame_unref(fr);
        }
    av_frame_free(&fr);
    av_packet_free(&pk);
    avcodec_free_context(&d);
}

static double fromPQ(double v) {   // to linear light, 1 = 203 cd/m² (white of normal pictures in HDR)
    double p = pow(v, 1 / 78.84375);
    return pow(MAX(p - 0.8359375, 0) / (18.8515625 - 18.6875 * p), 1 / 0.1593017578125) * 10000 / 203;
}

// HDR (PQ, BT.2020) to ordinary sRGB, highlights compressed; otherwise it would look gray.
static void toneMap(uint16_t *px, size_t n) {
    static double lin[4096]; static uint8_t gam[4096];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (int i = 0; i < 4096; i++) { lin[i] = fromPQ(i / 4095.0); gam[i] = (uint8_t)lround(255 * pow(i / 4095.0, 1 / 2.2)); }
    });
    for (size_t i = 0; i < n; i++, px += 3) {
        double r = lin[px[0] >> 4], g = lin[px[1] >> 4], b = lin[px[2] >> 4];
        double c[3] = { 1.6605 * r - 0.5876 * g - 0.0728 * b, -0.1246 * r + 1.1329 * g - 0.0083 * b, -0.0182 * r - 0.1006 * g + 1.1187 * b };
        double top = MAX(MAX(c[0], c[1]), MAX(c[2], 1e-6)), k = (1 + top / 25) / (1 + top) * 1.25;
        for (int j = 0; j < 3; j++) px[j] = (uint16_t)(gam[(int)(MIN(MAX(c[j] * k, 0), 1) * 4095)] * 257);
    }
}

// `detail`: how much the brightness varies; near 0 for black or plain frames.
static CF_RETURNS_RETAINED CGImageRef createPicture(const AVFrame *fr, const AVStream *st, double *detail) {
    // Dolby Vision profile 5 has colors of its own, which nothing here can convert.
    const AVPacketSideData *dv = av_packet_side_data_get(st->codecpar->coded_side_data, st->codecpar->nb_coded_side_data, AV_PKT_DATA_DOVI_CONF);
    if (dv && ((const AVDOVIDecoderConfigurationRecord *)dv->data)->dv_profile == 5) return NULL;
    AVRational sar = fr->sample_aspect_ratio.num ? fr->sample_aspect_ratio : st->sample_aspect_ratio;
    double aspect = fr->width / (double)MAX(fr->height, 1) * (sar.num > 0 && sar.den > 0 ? av_q2d(sar) : 1);
    if (!(aspect > 0.2 && aspect < 5)) return NULL;
    int w = 800, h = (int)lround(w / aspect);
    struct SwsContext *sw = sws_getContext(fr->width, fr->height, fr->format, w, h, AV_PIX_FMT_RGB48LE, SWS_AREA, NULL, NULL, NULL);
    if (!sw) return NULL;
    int cs = fr->colorspace == AVCOL_SPC_BT2020_NCL ? SWS_CS_BT2020 : fr->colorspace == AVCOL_SPC_BT709 || (fr->colorspace == AVCOL_SPC_UNSPECIFIED && fr->height > 576) ? SWS_CS_ITU709 : SWS_CS_ITU601;
    sws_setColorspaceDetails(sw, sws_getCoefficients(cs), fr->color_range == AVCOL_RANGE_JPEG, sws_getCoefficients(SWS_CS_DEFAULT), 1, 0, 1 << 16, 1 << 16);
    NSMutableData *rgb = [NSMutableData dataWithLength:(NSUInteger)(w * h * 6)];
    uint8_t *dst[4] = { rgb.mutableBytes }; int stride[4] = { w * 6 };
    int ok = sws_scale(sw, (const uint8_t *const *)fr->data, fr->linesize, 0, fr->height, dst, stride);
    sws_freeContext(sw);
    if (ok <= 0) return NULL;
    uint16_t *p = rgb.mutableBytes;
    if (fr->color_trc == AVCOL_TRC_SMPTE2084) toneMap(p, (size_t)w * h);

    // Bars: rows and columns where nothing is brighter than near-black.
#define LIGHT(x, y) (p[((y) * w + (x)) * 3 + 1] > 32 * 257 || p[((y) * w + (x)) * 3] > 40 * 257)
    int top = 0, bottom = h, left = 0, right = w;
    int (^rowLit)(int) = ^int(int y) { int n = 0; for (int x = 0; x < w; x += 2) n += LIGHT(x, y); return n > w / 100; };
    while (top < h / 3 && !rowLit(top)) top++;
    while (bottom > h * 2 / 3 && !rowLit(bottom - 1)) bottom--;
    int (^colLit)(int) = ^int(int x) { int n = 0; for (int y = top; y < bottom; y += 2) n += LIGHT(x, y); return n > h / 100; };
    while (left < w / 4 && !colLit(left)) left++;
    while (right > w * 3 / 4 && !colLit(right - 1)) right--;
#undef LIGHT
    if (top == h / 3 || bottom == h * 2 / 3) { top = 0; bottom = h; }   // a dark scene, not bars
    if (left == w / 4 || right == w * 3 / 4) { left = 0; right = w; }
    int cw = right - left, ch = bottom - top;                          // then 16:9 from the middle
    if (cw * 9 > ch * 16) { int n = ch * 16 / 9; left += (cw - n) / 2; cw = n; } else { int n = cw * 9 / 16; top += (ch - n) / 3; ch = n; }
    if (cw < 64 || ch < 36) return NULL;

    double s = 0, s2 = 0;
    NSMutableData *out = [NSMutableData dataWithLength:(NSUInteger)(cw * ch * 4)];
    uint8_t *o = out.mutableBytes;
    for (int y = 0; y < ch; y++)
        for (int x = 0; x < cw; x++, o += 4) {
            const uint16_t *q = p + ((y + top) * w + x + left) * 3;
            o[0] = q[0] >> 8; o[1] = q[1] >> 8; o[2] = q[2] >> 8; o[3] = 255;
            double l = 0.3 * o[0] + 0.6 * o[1] + 0.1 * o[2];
            s += l; s2 += l * l;
        }
    const double n = (double)cw * ch, mean = s / n;
    *detail = sqrt(MAX(s2 / n - mean * mean, 0)) * MIN(1, mean / 45);   // dark ones count less
    CGDataProviderRef dp = CGDataProviderCreateWithCFData((__bridge CFDataRef)out);
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGImageRef im = CGImageCreate((size_t)cw, (size_t)ch, 8, 32, (size_t)cw * 4, space, kCGImageAlphaNoneSkipLast | kCGBitmapByteOrderDefault, dp, NULL, true, kCGRenderingIntentDefault);
    CGColorSpaceRelease(space);
    CGDataProviderRelease(dp);
    return im;
}
@end
