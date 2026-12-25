#import "FileInfo.h"
#import "Packets.h"
#include <libavutil/dovi_meta.h>
#include <libavutil/mastering_display_metadata.h>
#include <libavutil/pixdesc.h>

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

NSString *hms(double s) {
    long t = lround(s);
    return [NSString stringWithFormat:@"%ld:%02ld:%02ld", t / 3600, t / 60 % 60, t % 60];
}

static NSString *describeStream(const AVFormatContext *fmt, unsigned i, BOOL playing) {
    AVStream *st = fmt->streams[i];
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
    NSString *line = [NSString stringWithFormat:@"%@ #%-2u %-9s %@  %@", playing ? @"▶" : @" ",
                      i, type, lg, [f componentsJoinedByString:@", "]];
    if (title && title->value[0]) line = [line stringByAppendingFormat:@"  “%@”", tagString(title->value)];
    NSString *more = p->codec_type == AVMEDIA_TYPE_VIDEO && !(st->disposition & AV_DISPOSITION_ATTACHED_PIC) ? videoDetails(st) : nil;
    if (more) line = [line stringByAppendingFormat:@"\n%21s%@", "", more];
    return line;
}

NSString *describeMediaFile(AVFormatContext *fmt, NSString *path, NSString *coverFile, double duration,
                            int video, int audio, NSString *playing) {
    NSMutableString *s = [NSMutableString string];
    [s appendFormat:@"File       %@\n", path.lastPathComponent];
    [s appendFormat:@"Folder     %@\n", [NSURL fileURLWithPath:path].URLByDeletingLastPathComponent.path];
    unsigned long long size = [[NSFileManager.defaultManager attributesOfItemAtPath:path error:nil] fileSize];
    if (size) [s appendFormat:@"Size       %@\n", sizeString((long long)size)];
    [s appendFormat:@"Container  %s\n", fmt->iformat->long_name ?: fmt->iformat->name];
    [s appendFormat:@"Duration   %@\n", hms(duration)];
    if (fmt->bit_rate > 0) [s appendFormat:@"Bitrate    %.1f Mb/s overall\n", fmt->bit_rate / 1e6];
    const AVDictionaryEntry *title = av_dict_get(fmt->metadata, "title", NULL, 0);
    if (title && title->value[0]) [s appendFormat:@"Title      %@\n", tagString(title->value)];
    const AVDictionaryEntry *enc = av_dict_get(fmt->metadata, "encoder", NULL, 0);
    if (enc && enc->value[0]) [s appendFormat:@"Written by %@\n", tagString(enc->value)];
    if (coverFile) [s appendFormat:@"Cover      %@ (from folder)\n", coverFile];
    const AVDictionaryEntry *ct = av_dict_get(fmt->metadata, "creation_time", NULL, 0);
    if (ct && ct->value[0]) {
        NSString *t = [tagString(ct->value) stringByReplacingOccurrencesOfString:@"T" withString:@" "];
        [s appendFormat:@"Created    %@\n", [t substringToIndex:MIN(t.length, 19)]];
    }

    [s appendFormat:@"\nPlaying\n%@", playing];

    [s appendString:@"\nStreams (▶ = playing)\n"];
    for (unsigned i = 0; i < fmt->nb_streams; i++) [s appendFormat:@"%@\n", describeStream(fmt, i, (int)i == video || (int)i == audio)];

    if (fmt->nb_chapters) [s appendFormat:@"\nChapters (%u)\n", fmt->nb_chapters];
    for (unsigned i = 0; i < fmt->nb_chapters; i++) {
        const AVChapter *c = fmt->chapters[i];
        const AVDictionaryEntry *ctitle = av_dict_get(c->metadata, "title", NULL, 0);
        [s appendFormat:@"  %2u  %@  %@\n", i + 1, hms(c->start * av_q2d(c->time_base)), ctitle ? tagString(ctitle->value) : @""];
    }
    return s;
}

// Matroska tag names are matched case-insensitively.
@implementation FileTags

- (instancetype)initWithFormat:(AVFormatContext *)fmt path:(NSString *)path {
    if (!(self = [super init])) return nil;
    NSString *(^tag)(const char *) = ^NSString *(const char *k) {
        const AVDictionaryEntry *e = av_dict_get(fmt->metadata, k, NULL, 0);
        return e && e->value[0] ? tagString(e->value) : nil;
    };
    _title = tag("title");
    _artist = tag("artist") ?: tag("album_artist");
    _album = tag("album");

    // Cover: an attached picture (FFmpeg turns Matroska image attachments into these),
    // else any image attachment; a picture named "cover…" wins.
    int bestScore = -1;
    for (unsigned i = 0; i < fmt->nb_streams; i++) {
        AVStream *st = fmt->streams[i];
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
    if (!_coverArt) [self readFolderCover:path];
    return self;
}

// Cover art from the file's folder, for files with none embedded: an image named
// after the file, else cover/folder/front/albumart. Names match case-insensitively
// (one directory listing, so it also works on case-sensitive NFS shares).
- (void)readFolderCover:(NSString *)path {
    NSString *dir = path.stringByDeletingLastPathComponent;
    NSArray<NSString *> *names = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil];
    if (!names.count) return;
    NSString *stem = path.lastPathComponent.stringByDeletingPathExtension.lowercaseString;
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

@end
