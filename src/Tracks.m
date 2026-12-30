#import "Tracks.h"
#import "SACD.h"
#import "Album.h"

static const unsigned long long kMaxCueBytes = 1 << 20;
static const double kStartSlack = 0.005;   // a seek may land a hair before the track's start

@implementation MediaTrack
- (instancetype)initWithNumber:(int)number title:(NSString *)title performer:(NSString *)performer start:(double)start {
    if ((self = [super init])) { _number = number; _title = [title copy]; _performer = spacedNames(performer); _start = start; }
    return self;
}
@end

NSUInteger trackIndexAt(NSArray<MediaTrack *> *tracks, double t) {
    if (!tracks.count) return NSNotFound;
    NSUInteger k = 0;
    while (k + 1 < tracks.count && tracks[k + 1].start <= t + kStartSlack) k++;
    return k;
}

// FFmpeg puts a bare ";" between several ARTIST fields.
NSString *spacedNames(NSString *tag) {
    return [tag stringByReplacingOccurrencesOfString:@"\\s*;[\\s;]*(?=[^\\s;])" withString:@"; " options:NSRegularExpressionSearch range:NSMakeRange(0, tag.length)];
}

NSString *composerNames(NSString *tag) {
    static NSRegularExpression *dates;   // "(1678-1741)", "(b. 1977)", "(c. 1450–1521)"; not "(Sigr. Opfermand)"
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dates = [NSRegularExpression regularExpressionWithPattern:@"\\s*[(\\[](?=[^()\\[\\]]*\\d{3})(?:\\b(?:born|died|circa|ca|fl|b|d|c)\\b|[\\d\\s.,/?*†–—-])*[)\\]]"
                                                          options:NSRegularExpressionCaseInsensitive error:nil];
    });
    NSMutableOrderedSet<NSString *> *names = [NSMutableOrderedSet orderedSet];
    // Only at semicolons: a comma may belong to a name ("Bach, Johann Sebastian").
    for (NSString *part in [tag componentsSeparatedByString:@";"]) {
        NSString *n = [dates stringByReplacingMatchesInString:part options:0 range:NSMakeRange(0, part.length) withTemplate:@""];
        n = [n stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (n.length) [names addObject:n];
    }
    return names.count ? [names.array componentsJoinedByString:@", "] : nil;
}
BOOL isOneComposer(NSString *tag) {
    NSUInteger n = 0;
    for (NSString *part in [tag componentsSeparatedByString:@";"]) n += composerNames(part) != nil;
    return n == 1;
}
NSArray<NSString *> *trackComposers(NSArray<MediaTrack *> *tracks, NSString *albumTag) {
    NSString *all = tracks.count == 1 || isOneComposer(albumTag) ? composerNames(albumTag) : nil;
    NSMutableArray<NSString *> *r = [NSMutableArray array];
    BOOL any = NO;
    for (MediaTrack *t in tracks) {
        NSString *c = composerNames(t.composer) ?: all;
        any |= c != nil;
        [r addObject:c ?: @""];
    }
    return any ? r : @[];
}
NSString *commonComposer(NSArray<NSString *> *composers, NSString *albumNames) {
    if (!composers.count) return albumNames;
    for (NSString *c in composers) if (!c.length || ![c isEqualToString:composers[0]]) return nil;
    return composers[0];
}
NSArray<NSString *> *composerNotes(NSArray<NSString *> *composers, NSArray<NSString *> *works, NSArray<NSString *> **headings) {
    NSMutableArray<NSString *> *notes = [NSMutableArray array], *heads = [NSMutableArray array];
    for (NSUInteger k = 0; k < works.count; k++) { [notes addObject:@""]; [heads addObject:@""]; }
    *headings = heads;
    if (composers.count != works.count || commonComposer(composers, nil)) return notes;
    for (NSUInteger k = 0, e; k < works.count; k = e) {
        BOOL same = YES;
        for (e = k + 1; works[k].length && e < works.count && [works[e] isEqualToString:works[k]]; e++) same &= [composers[e] isEqualToString:composers[k]];
        if (works[k].length && same) { heads[k] = composers[k]; continue; }
        for (NSUInteger i = k; i < e; i++) notes[i] = composers[i];   // also if repeated: a gap would look unknown
    }
    return notes;
}

NSArray<NSString *> *trackWorks(NSArray<MediaTrack *> *tracks) {
    NSMutableArray<NSString *> *works = [NSMutableArray array];
    while (works.count < tracks.count) {
        NSUInteger i = works.count, n = 1;
        NSString *t = tracks[i].title, *work = @"";
        // Longest first; both titles need something after the colon.
        NSRange r = NSMakeRange(t.length, 0);
        while (i + 1 < tracks.count && (r = [t rangeOfString:@": " options:NSBackwardsSearch range:NSMakeRange(0, r.location)]).location != NSNotFound) {
            NSString *head = [t substringToIndex:NSMaxRange(r)], *next = tracks[i + 1].title;
            if (r.location == 0 || head.length >= t.length || ![next hasPrefix:head] || next.length <= head.length) continue;
            work = [t substringToIndex:r.location];
            while (i + n < tracks.count && [tracks[i + n].title hasPrefix:head] && tracks[i + n].title.length > head.length) n++;
            break;
        }
        while (n--) [works addObject:work];
    }
    return works;
}

NSString *yearIn(NSString *date) {
    if (!date) return nil;
    NSRange r = [date rangeOfString:@"(?<!\\d)(18|19|20)\\d\\d(?=(\\d{4})?(?!\\d))" options:NSRegularExpressionSearch];
    return r.location == NSNotFound ? nil : [date substringWithRange:NSMakeRange(r.location, 4)];
}

static const NSInteger kUnread = 3;   // the sheet, or the folder it names a file of
static NSError *cueError(NSString *msg) {
    return [NSError errorWithDomain:@"PlayAtmos" code:2 userInfo:@{NSLocalizedDescriptionKey: msg}];
}

static BOOL tooLarge(NSString *path) {
    return [NSFileManager.defaultManager attributesOfItemAtPath:path.stringByResolvingSymlinksInPath error:nil].fileSize > kMaxCueBytes;
}

// Cue sheets carry no encoding: UTF-8 (or UTF-16 with a BOM) if valid, else Windows Latin 1.
static NSString *readCue(NSString *path) {
    NSDictionary *at = [NSFileManager.defaultManager attributesOfItemAtPath:path.stringByResolvingSymlinksInPath error:nil];
    if (!at || at.fileSize > kMaxCueBytes) return nil;
    NSData *d = [NSData dataWithContentsOfFile:path];
    if (!d) return nil;
    const uint8_t *b = d.bytes;
    if (d.length >= 2 && ((b[0] == 0xFF && b[1] == 0xFE) || (b[0] == 0xFE && b[1] == 0xFF)))
        return [[NSString alloc] initWithData:d encoding:NSUTF16StringEncoding];
    if (d.length >= 3 && b[0] == 0xEF && b[1] == 0xBB && b[2] == 0xBF) d = [d subdataWithRange:NSMakeRange(3, d.length - 3)];
    return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding]
        ?: [[NSString alloc] initWithData:d encoding:NSWindowsCP1252StringEncoding]
        ?: [[NSString alloc] initWithData:d encoding:NSISOLatin1StringEncoding];
}

static NSString *unquote(NSString *s) {
    s = [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (s.length >= 2 && [s hasPrefix:@"\""] && [s hasSuffix:@"\""]) s = [s substringWithRange:NSMakeRange(1, s.length - 2)];
    return s;
}

// FILE "name" TYPE  or  FILE name TYPE.  Only the last path component is kept (Windows or
// Unix separators): the audio is looked for next to the cue sheet, nowhere else.
static NSString *fileName(NSString *arg) {
    NSRange q = [arg rangeOfString:@"\"" options:NSBackwardsSearch];
    if ([arg hasPrefix:@"\""] && q.location > 0) arg = [arg substringWithRange:NSMakeRange(1, q.location - 1)];
    else {
        NSRange sp = [arg rangeOfString:@" " options:NSBackwardsSearch];
        if (sp.location != NSNotFound) arg = [arg substringToIndex:sp.location];
    }
    return [arg stringByReplacingOccurrencesOfString:@"\\" withString:@"/"].lastPathComponent;
}

// mm:ss:ff, 75 frames per second; minutes may exceed 99. Negative if malformed.
static double cueTime(NSString *s) {
    int m, sec, f;
    if (sscanf(s.UTF8String, "%d:%d:%d", &m, &sec, &f) != 3 || m < 0 || sec < 0 || sec > 59 || f < 0 || f > 74) return -1;
    return m * 60.0 + sec + f / 75.0;
}

// One FILE section of a sheet.
@interface CueFile : NSObject {
@public
    NSString *name;
    NSMutableArray<MediaTrack *> *tracks;
}
@end
@implementation CueFile
@end

BOOL isDiscFolder(NSString *folder) {
    return [folder.lastPathComponent rangeOfString:@"(\\b|_)(disc|disk|cd)[ _.-]*\\d+|^\\d{1,2}$" options:NSRegularExpressionSearch | NSCaseInsensitiveSearch].location != NSNotFound;
}

NSString *discName(NSString *path, BOOL albumFile) {
    NSString *above = path.stringByDeletingLastPathComponent;
    if (albumFile && isDiscFolder(above)) return above.lastPathComponent;
    return isDiscFolder(path) ? path.lastPathComponent : nil;
}

NSString *shownName(NSString *path) {
    NSString *n = path.lastPathComponent ?: @"", *ext = path.pathExtension.lowercaseString, *above = path.stringByDeletingLastPathComponent;
    if (isDiscFolder(above)) {
        if ([@[@"iso", @"cue"] containsObject:ext]) return shownName(above);
        if ([albumFileTypes() containsObject:ext]) return [NSString stringWithFormat:@"%@ · %@", n, above.lastPathComponent];   // the whole disc or a track of it
    }
    return isDiscFolder(path) ? [NSString stringWithFormat:@"%@ · %@", path.stringByDeletingLastPathComponent.lastPathComponent, n] : n;
}

@implementation CueSheet

+ (NSArray<CueFile *> *)parse:(NSString *)text title:(NSString **)title performer:(NSString **)performer year:(NSString **)year label:(NSString **)label composer:(NSString **)composer {
    NSMutableArray<CueFile *> *files = [NSMutableArray array];
    NSString *tTitle = nil, *tPerf = nil, *tComp = nil;
    int number = 0;          // current TRACK, 0 outside audio tracks
    BOOL inTracks = NO;
    for (NSString *raw in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *line = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        NSRange sp = [line rangeOfCharacterFromSet:NSCharacterSet.whitespaceCharacterSet];
        if (sp.location == NSNotFound) continue;
        NSString *key = [line substringToIndex:sp.location].uppercaseString;
        NSString *arg = [[line substringFromIndex:sp.location] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if ([key isEqualToString:@"FILE"]) {
            CueFile *f = [CueFile new];
            f->name = fileName(arg); f->tracks = [NSMutableArray array];
            [files addObject:f];
        } else if ([key isEqualToString:@"TRACK"]) {
            inTracks = YES;
            number = [arg.uppercaseString hasSuffix:@"AUDIO"] ? arg.intValue : 0;
            tTitle = tPerf = tComp = nil;
        } else if ([key isEqualToString:@"TITLE"]) {
            NSString *v = unquote(arg);
            if (!v.length) continue;
            if (inTracks) tTitle = v; else *title = v;
        } else if ([key isEqualToString:@"REM"] && !inTracks && [arg.uppercaseString hasPrefix:@"DATE "]) {
            *year = yearIn([arg substringFromIndex:5]);
        } else if ([key isEqualToString:@"REM"] && !inTracks && [arg.uppercaseString hasPrefix:@"LABEL "]) {
            NSString *v = unquote([arg substringFromIndex:6]);
            if (v.length) *label = v;
        } else if ([key isEqualToString:@"PERFORMER"]) {
            NSString *v = unquote(arg);
            if (!v.length) continue;
            if (inTracks) tPerf = v; else *performer = v;
        } else if ([key isEqualToString:@"SONGWRITER"]) {
            NSString *v = unquote(arg);
            if (!v.length) continue;
            if (inTracks) tComp = v; else *composer = v;
        } else if ([key isEqualToString:@"INDEX"] && number > 0 && files.count && arg.intValue == 1) {
            NSRange s2 = [arg rangeOfCharacterFromSet:NSCharacterSet.whitespaceCharacterSet];
            if (s2.location == NSNotFound) continue;
            double t = cueTime([[arg substringFromIndex:s2.location] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]);
            NSMutableArray<MediaTrack *> *tr = files.lastObject->tracks;
            [tr addObject:[[MediaTrack alloc] initWithNumber:number title:tTitle ?: [NSString stringWithFormat:@"Track %d", number]
                                                   performer:tPerf start:t]];
            tr.lastObject.composer = tComp;
            tr.lastObject.untitled = !tTitle;
            number = 0;
        }
    }
    return files;
}

- (instancetype)initWithPath:(NSString *)path audio:(NSString *)audio file:(CueFile *)f title:(NSString *)title performer:(NSString *)performer year:(NSString *)year label:(NSString *)label composer:(NSString *)composer {
    if ((self = [super init])) { _path = path; _audioPath = audio; _tracks = [f->tracks copy]; _title = title; _performer = spacedNames(performer); _year = year; _label = label; _composer = composer; }
    return self;
}

// The named file in dir (any case), else one with the same base name and an audio extension
// (sheets often still name the .wav an album was compressed from).
static NSString *findAudio(NSString *dir, NSString *name, NSString *cueStem) {
    NSArray<NSString *> *names = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil];
    for (NSString *n in names) if (![n.pathExtension.lowercaseString isEqualToString:@"cue"] && [n caseInsensitiveCompare:name] == NSOrderedSame) return [dir stringByAppendingPathComponent:n];
    NSArray *exts = @[@"wv", @"flac", @"wav", @"mka", @"mkv", @"m4a", @"ape", @"dsf"];
    for (NSString *stem in @[name.stringByDeletingPathExtension, cueStem])
        for (NSString *e in exts)
            for (NSString *n in names)
                if ([n.pathExtension.lowercaseString isEqualToString:e] && [n.stringByDeletingPathExtension caseInsensitiveCompare:stem] == NSOrderedSame)
                    return [dir stringByAppendingPathComponent:n];
    return nil;
}

// Without those whose times are malformed or out of order.
static NSMutableArray<MediaTrack *> *wellTimed(NSArray<MediaTrack *> *tracks) {
    NSMutableArray<MediaTrack *> *r = [NSMutableArray array];
    for (MediaTrack *t in tracks) if (t.start >= 0 && (!r.count || t.start > r.lastObject.start)) [r addObject:t];
    return r;
}

+ (instancetype)sheetWithPath:(NSString *)path error:(NSError **)error {
    NSString *text = readCue(path), *title = nil, *perf = nil, *year = nil, *label = nil, *comp = nil;
    NSString *msg = nil, *audio = nil;
    NSArray<CueFile *> *files = text ? [self parse:text title:&title performer:&perf year:&year label:&label composer:&comp] : nil;
    if (files.count == 1) audio = findAudio(path.stringByDeletingLastPathComponent, files[0]->name, path.lastPathComponent.stringByDeletingPathExtension);
    // For a disc image only the names count, also those of the album alone.  What was found decides, not what the sheet names:
    // it may be older than a conversion of the image.
    const BOOL image = audio && [SACDisc isImage:audio];
    if (files.count == 1 && !image) files[0]->tracks = wellTimed(files[0]->tracks);
    if (!text) msg = @"Could not read the cue sheet.";
    else if (!files.count) msg = @"The cue sheet doesn't name an audio file.";
    else if (files.count > 1)
        msg = [NSString stringWithFormat:@"The cue sheet lists %lu separate audio files. Only cue sheets for a single file are supported; open the audio files themselves.", (unsigned long)files.count];
    else if (!files[0]->tracks.count && !image) msg = @"The cue sheet has no audio tracks.";
    else if (!audio)
        msg = [NSString stringWithFormat:@"The cue sheet's audio file “%@” is not in the same folder.", files[0]->name];
    if (msg) {
        BOOL unread = !text ? !tooLarge(path) : files.count == 1 && !audio && ![NSFileManager.defaultManager contentsOfDirectoryAtPath:path.stringByDeletingLastPathComponent error:nil];
        if (error) *error = unread ? [NSError errorWithDomain:@"PlayAtmos" code:kUnread userInfo:@{NSLocalizedDescriptionKey: msg}] : cueError(msg);
        return nil;
    }
    return [[self alloc] initWithPath:path audio:audio file:files[0] title:title performer:perf year:year label:label composer:comp];
}

+ (instancetype)sheetBesideAudio:(NSString *)audioPath { BOOL unread; return [self sheetBesideAudio:audioPath unread:&unread]; }
+ (instancetype)sheetBesideAudio:(NSString *)audioPath unread:(BOOL *)unread {
    NSString *dir = audioPath.stringByDeletingLastPathComponent, *stem = audioPath.lastPathComponent.stringByDeletingPathExtension;
    NSArray<NSString *> *names = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil];
    *unread = !names;
    for (NSString *n in names) {
        if (![n.pathExtension.lowercaseString isEqualToString:@"cue"] ||
            [n.stringByDeletingPathExtension caseInsensitiveCompare:stem] != NSOrderedSame) continue;
        NSError *e;
        CueSheet *c = [self sheetWithPath:[dir stringByAppendingPathComponent:n] error:&e];
        *unread |= e.code == kUnread;
        // compare:, not isEqualToString: a path from a URL has its accents decomposed, a name read from the folder may not.
        if (c && [c.audioPath.lastPathComponent compare:audioPath.lastPathComponent] == NSOrderedSame) return c;
    }
    return nil;
}
@end

NSString *trackClock(double s) {
    long t = (long)s;
    return t >= 3600 ? [NSString stringWithFormat:@"%ld:%02ld:%02ld", t / 3600, t / 60 % 60, t % 60]
                     : [NSString stringWithFormat:@"%ld:%02ld", t / 60, t % 60];
}
