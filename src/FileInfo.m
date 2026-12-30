#import <ImageIO/ImageIO.h>
#include <dirent.h>
#import "FileInfo.h"
#import "Packets.h"
#import "Tracks.h"
#include <libavutil/dovi_meta.h>
#include <libavutil/mastering_display_metadata.h>
#include <libavutil/pixdesc.h>

// Bitrate of a stream: codec parameters, else the Matroska statistics tag
// mkvmerge writes ("BPS", possibly with a language suffix).
int64_t streamBitrate(const AVStream *st) {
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
        if (!strncmp(lay, "quad", 4)) lay[0] = 'Q';   // as everywhere else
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
    const AVDictionaryEntry *comp = av_dict_get(fmt->metadata, "composer", NULL, 0);
    NSString *composer = comp ? composerNames(tagString(comp->value)) : nil;
    if (composer) [s appendFormat:@"Composer   %@\n", composer];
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

// FFmpeg gives these tags one name in every format, except that in WavPack it knows only APE's own "Track" and "Disc".
NSString *commonTag(const AVFormatContext *fmt, const char *name) {
    NSDictionary<NSString *, NSArray<NSString *> *> *others = @{ @"album_artist": @[@"ALBUMARTIST", @"Album Artist"], @"track": @[@"TRACKNUMBER"], @"disc": @[@"DISCNUMBER"] };
    for (NSString *k in [@[@(name)] arrayByAddingObjectsFromArray:others[@(name)] ?: @[]]) {
        const AVDictionaryEntry *e = av_dict_get(fmt->metadata, k.UTF8String, NULL, 0);
        if (e && e->value[0]) return tagString(e->value);
    }
    return nil;
}

NSString *tagYear(const AVFormatContext *fmt) {
    for (NSString *k in @[@"originaldate", @"originalyear", @"original_date", @"TDOR", @"TORY", @"date", @"year", @"date_released"]) {
        const AVDictionaryEntry *e = av_dict_get(fmt->metadata, k.UTF8String, NULL, 0);
        NSString *y = e ? yearIn(tagString(e->value)) : nil;
        if (y) return y;
    }
    return nil;
}

NSString *tagLabel(const AVFormatContext *fmt) {
    for (NSString *k in @[@"label", @"organization", @"publisher"]) {
        const AVDictionaryEntry *e = av_dict_get(fmt->metadata, k.UTF8String, NULL, 0);
        NSString *l = e ? [tagString(e->value) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : nil;
        if (l.length) return l;
    }
    return nil;
}

// Only in brackets: a bare number may belong to the title.
NSString *folderYear(NSString *folder) {
    NSString *n = folder.lastPathComponent;
    if ([n rangeOfString:@"^(dis[ck]|cd)[ ._-]*\\d+" options:NSRegularExpressionSearch | NSCaseInsensitiveSearch].location != NSNotFound)
        n = folder.stringByDeletingLastPathComponent.lastPathComponent;
    NSRange r = [n rangeOfString:@"[(\\[](19|20)\\d\\d[)\\]]" options:NSRegularExpressionSearch];
    return r.location == NSNotFound ? nil : [n substringWithRange:NSMakeRange(r.location + 1, 4)];
}

// A file's name for comparing. Accents are decomposed in a path from a URL, but maybe not in the folder.
static NSString *stemOf(NSString *name) { return name.stringByDeletingPathExtension.lowercaseString.precomposedStringWithCanonicalMapping; }

static NSString *absolute(NSString *path) {
    return path.absolutePath ? path : [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:path];
}

static NSArray<NSString *> *imageTypes(void) { return @[@"jpg", @"jpeg", @"png", @"webp", @"heic", @"tif", @"tiff", @"bmp", @"gif"]; }   // preferred first
static NSArray<NSString *> *coverNames(void) { return @[@"cover", @"folder", @"front", @"albumart"]; }
BOOL isCoverName(NSString *file) { return [imageTypes() containsObject:file.pathExtension.lowercaseString] && [coverNames() containsObject:stemOf(file)]; }

// Width times height; 0 if it is no image, or damaged.
static NSInteger pixelsOf(NSData *data) {
    CGImageSourceRef src = data ? CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL) : NULL;
    NSInteger n = 0;
    if (src && CGImageSourceGetCount(src) > 0 && CGImageSourceGetStatusAtIndex(src, 0) == kCGImageStatusComplete) {
        NSDictionary *d = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
        n = [d[(id)kCGImagePropertyPixelWidth] integerValue] * [d[(id)kCGImagePropertyPixelHeight] integerValue];
    }
    if (src) CFRelease(src);
    return n;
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
    _artist = spacedNames(tag("artist") ?: commonTag(fmt, "album_artist"));
    _albumArtist = spacedNames(commonTag(fmt, "album_artist")) ?: _artist;
    _album = tag("album");
    _composer = tag("composer");
    _year = tagYear(fmt);
    _label = tagLabel(fmt);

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
    if (!_coverArt) { [self readFolderCover:path]; return self; }
    // An image with one of the usual names was put there on purpose: it wins, unless it is smaller (some programs leave
    // tiny "folder.jpg" files). Not for films.
    for (unsigned i = 0; i < fmt->nb_streams; i++)
        if (fmt->streams[i]->codecpar->codec_type == AVMEDIA_TYPE_VIDEO && !(fmt->streams[i]->disposition & AV_DISPOSITION_ATTACHED_PIC)) return self;
    if (path.length) [self coverIn:absolute(path).stringByDeletingLastPathComponent prefix:@"" stem:nil named:MAX(pixelsOf(_coverArt), 1) folders:NULL];
    return self;
}

// Cover art from the folder, for files with none embedded (for the others see above).  In order: an image named after the file;
// cover/folder/front/albumart; a name with such a word in it; one like the folder's name; any image
// that isn't evidently something else (back, disc, booklet...).  First in the file's own folder, then in
// subfolders such as "Scans", then in the folder above (for sets with a folder per disc).
- (void)readFolderCover:(NSString *)path {
    if (!path.length) return;
    // Absolute, as the folder above is needed too.
    path = absolute(path);
    NSString *dir = path.stringByDeletingLastPathComponent;
    NSString *stem = stemOf(path.lastPathComponent);
    NSArray<NSString *> *subs;
    if ([self coverIn:dir prefix:@"" stem:stem named:0 folders:&subs]) return;
    NSSet *art = [NSSet setWithArray:@[@"art", @"arts", @"artwork", @"artworks", @"cover", @"covers", @"scan", @"scans", @"image", @"images", @"booklet", @"pictures"]];
    for (NSString *d in subs)
        if ([art containsObject:d.lowercaseString] &&
            [self coverIn:[dir stringByAppendingPathComponent:d] prefix:[d stringByAppendingString:@"/"] stem:nil named:0 folders:NULL]) return;
    [self coverIn:dir.stringByDeletingLastPathComponent prefix:@"../" stem:nil named:0 folders:NULL];
}

// Letters and digits only, lowercase.
static NSString *plain(NSString *s) {
    return [[s.lowercaseString.precomposedStringWithCanonicalMapping componentsSeparatedByCharactersInSet:NSCharacterSet.alphanumericCharacterSet.invertedSet] componentsJoinedByString:@""];
}

// How likely an image is the cover, by its name; 0: not.  `guess`: also accept other names than
// the usual ones.
static int coverRank(NSString *name, NSString *stem, NSString *folder, BOOL guess) {
    NSString *n = stemOf(name);
    if (stem && [n isEqualToString:stem]) return 100;
    NSUInteger k = [coverNames() indexOfObject:n];
    if (k != NSNotFound) return 90 - (int)k;
    if (!guess) return 0;
    NSMutableSet *words = [NSMutableSet set];
    for (NSString *w in [n componentsSeparatedByCharactersInSet:NSCharacterSet.letterCharacterSet.invertedSet]) [words addObject:w];
    if ([words intersectsSet:[NSSet setWithArray:@[@"spectrogram", @"spectrograms", @"spectrum", @"thumb", @"thumbnail"]]]) return 0;
    NSString *f = plain(folder), *p = plain(n);
    BOOL like = p.length >= 5 && ([f containsString:p] || (f.length >= 5 && [p containsString:f]));
    BOOL other = [words intersectsSet:[NSSet setWithArray:@[@"back", @"backcover", @"rear", @"inside", @"inner", @"inlay", @"inlet", @"tray", @"traycard",
                                                            @"booklet", @"matrix", @"obi", @"spine"]]];
    if (!other && ([words intersectsSet:[NSSet setWithArray:@[@"front", @"frontcover", @"folder", @"albumart"]]] ||
                   ([n containsString:@"cover"] && ![n containsString:@"discover"] && ![n containsString:@"recover"]))) return 70;
    if (like) return other ? 30 : 60;   // (other: "Back to Black", or a back cover)
    if (other || [words intersectsSet:[NSSet setWithArray:@[@"disc", @"disk", @"cd", @"sacd", @"dvd", @"bluray", @"label", @"sticker", @"logo", @"screenshot", @"screen", @"box", @"outside"]]]) return 0;
    return 40;
}

// Takes the likeliest cover in `dir`; NO if there is none.  `stem`: the played file, if it is in there.
// `named`: 0, or only an image with one of the usual names and at least so many pixels.
- (BOOL)coverIn:(NSString *)dir prefix:(NSString *)prefix stem:(NSString *)stem named:(NSInteger)named folders:(NSArray **)folders {
    NSArray *exts = imageTypes();
    NSArray *docs = @[@"pdf", @"cue", @"txt", @"log", @"nfo", @"m3u", @"m3u8", @"xml", @"md5", @"sfv", @"torrent", @"url", @"html", @"accurip"];
    NSMutableArray<NSString *> *images = [NSMutableArray array], *subs = [NSMutableArray array];
    NSMutableSet<NSString *> *others = [NSMutableSet set];   // names of the media files
    DIR *d = opendir(dir.UTF8String);
    if (!d) return NO;
    for (struct dirent *e; (e = readdir(d)); ) {
        NSString *n = e->d_name[0] == '.' ? nil : @(e->d_name);   // no hidden files ("._x.jpg" isn't an image)
        if (!n) continue;
        NSString *x = n.pathExtension.lowercaseString;
        if (e->d_type == DT_DIR) [subs addObject:n];
        else if ([exts containsObject:x]) [images addObject:n];
        else if (![docs containsObject:x]) [others addObject:stemOf(n)];
    }
    closedir(d);
    [subs sortUsingSelector:@selector(localizedStandardCompare:)];
    if (folders) *folders = subs;
    // Many subfolders: a whole library, whose images needn't have to do with this file.
    BOOL guess = subs.count <= 12;
    if (!guess && !stem) return NO;
    NSMutableDictionary<NSString *, NSNumber *> *rank = [NSMutableDictionary dictionary];
    for (NSString *n in images) {
        if (named && !isCoverName(n)) continue;
        // Named after another file here: that one's picture (or its spectrogram).
        NSString *s = stemOf(n);
        int r = [others containsObject:s] && !(stem && [s isEqualToString:stem]) ? 0 : coverRank(n, stem, dir.lastPathComponent, guess);
        if (r) rank[n] = @(r);
    }
    NSArray<NSString *> *best = [rank.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        NSComparisonResult c = [rank[b] compare:rank[a]];
        if (c == NSOrderedSame) c = [@([exts indexOfObject:a.pathExtension.lowercaseString]) compare:@([exts indexOfObject:b.pathExtension.lowercaseString])];
        return c != NSOrderedSame ? c : [a localizedStandardCompare:b];
    }];
    for (NSUInteger i = 0; i < MIN(best.count, 3u); i++) {
        NSString *file = [dir stringByAppendingPathComponent:best[i]];
        unsigned long long size = [[NSFileManager.defaultManager attributesOfItemAtPath:file error:nil] fileSize];
        if (size == 0 || size > 32u << 20) continue;  // skip empty or implausibly large files
        NSData *data = [NSData dataWithContentsOfFile:file];
        if (pixelsOf(data) < MAX(named, 1)) continue;   // damaged, not an image, or smaller than the embedded one
        _coverArt = data;
        _coverFile = [prefix stringByAppendingString:best[i]];
        return YES;
    }
    return NO;
}

@end
