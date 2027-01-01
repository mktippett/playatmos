#import <Cocoa/Cocoa.h>
#import <ImageIO/ImageIO.h>
#import <CommonCrypto/CommonDigest.h>
#include <dirent.h>
#include <stdatomic.h>
#include <sys/stat.h>
#import "Library.h"
#import "Album.h"
#import "SACD.h"
#import "FileInfo.h"
#import "Films.h"
#import "Names.h"
#import "Posters.h"
#import "Tracks.h"

static const int kIndexVersion = 2;      // other versions: the albums are read again
static const int kThumbPixels = 400, kStillPixels = 640;
static const double kAskAgain = 30 * 86400;   // seconds until a film without a poster is looked up again
static const double kVersionSeconds = 40; // versions of an album may differ by this in length: other gaps, trimmed ends
static const double kSaveEvery = 15;     // seconds, while a scan finds new things: a long one may be interrupted

@implementation LibraryProblem
+ (instancetype)at:(nullable NSString *)path name:(nullable NSString *)name reason:(NSString *)reason {
    LibraryProblem *p = [LibraryProblem new];
    p->_path = path; p->_name = name; p->_reason = reason;
    return p;
}
- (NSString *)text { return _name ? [NSString stringWithFormat:@"%@: %@", _name, _reason] : _reason; }
@end

@interface LibraryAlbum ()
@property (readonly) NSString *path;        // the first of paths
@property (readonly) NSString *signature;   // of the files it was read from; changes when they do
- (BOOL)matches:(NSArray<NSString *> *)words;   // from searchWords
@property (readwrite) NSArray<LibraryAlbum *> *discs;
@property (readonly) BOOL readComposers;    // NO in an index from before they were kept
@property (readonly) BOOL namedCover;       // NO in an index from before "cover.jpg" won over an embedded picture
@property (readonly) BOOL allTagNames;      // NO in an index from before ALBUMARTIST was read in WavPack (commonTag)
@property (readonly) BOOL readLabel;        // NO in an index from before it was kept
@property (readonly, nullable) NSDate *asked;   // when a poster was looked for
@property (readonly) NSInteger channels, rate, bits;   // 0 in an index from before they were kept
@end

// For what was read only in part, as when a share fails: matches nothing, so the next scan reads it again.
static NSString *readAgain(NSString *signature) { return [signature stringByAppendingString:@"-again"]; }

// For searching: small letters without accents, and one space before each word: "Don't Stop!" -> " dont stop".
static NSString *plain(NSString *s) {
    NSMutableString *m = [s mutableCopy];
    CFStringTransform((__bridge CFMutableStringRef)m, NULL, CFSTR("Latin-ASCII"), false);   // ø, ß, curly quotes
    [m replaceOccurrencesOfString:@"'" withString:@"" options:NSLiteralSearch range:NSMakeRange(0, m.length)];
    NSString *f = [m stringByFoldingWithOptions:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch | NSWidthInsensitiveSearch locale:nil];
    NSMutableString *r = [NSMutableString string];
    for (NSString *w in [f componentsSeparatedByCharactersInSet:NSCharacterSet.alphanumericCharacterSet.invertedSet]) if (w.length) [r appendFormat:@" %@", w];
    return r;
}
NSString *searchForm(NSString *s) { return plain(s); }

@interface LibraryFilter ()
@property (readonly) NSSet<NSString *> *keys;   // see NameLink
@end
@implementation LibraryFilter
- (instancetype)initWithKind:(LibraryFilterKind)kind name:(NSString *)name range:(NSRange)range keys:(NSSet<NSString *> *)keys {
    if (!(self = [super init])) return nil;
    _kind = kind; _name = name; _range = range; _keys = keys;
    return self;
}
- (NSString *)albums { return [NSString stringWithFormat:@"albums %@ %@", _kind == LibraryFilterArtist ? @"by" : _kind == LibraryFilterYear ? @"of" : _kind == LibraryFilterLabel ? @"on" : @"with music by", _name]; }
- (LibraryFilter *)movedBy:(NSUInteger)n { return [[LibraryFilter alloc] initWithKind:_kind name:_name range:NSMakeRange(_range.location + n, _range.length) keys:_keys]; }
@end

// The names in a label tag, as ranges: always with ";" or " / " between them, "Columbia;Legacy", "Rhino / Warner Records".
// Compared as in a search; other forms ("Chandos Records") are for the tags.
static NSArray<NSValue *> *labelNames(NSString *tag) {
    static NSRegularExpression *between;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ between = [NSRegularExpression regularExpressionWithPattern:@"\\s*;\\s*|\\s+/\\s+" options:0 error:nil]; });
    NSMutableArray<NSValue *> *r = [NSMutableArray array];
    void (^add)(NSUInteger, NSUInteger) = ^(NSUInteger from, NSUInteger to) {
        NSRange name = NSMakeRange(from, to - from);
        if (plain([tag substringWithRange:name]).length) [r addObject:[NSValue valueWithRange:name]];
    };
    NSUInteger from = 0;
    for (NSTextCheckingResult *m in [between matchesInString:tag options:0 range:NSMakeRange(0, tag.length)]) { add(from, m.range.location); from = NSMaxRange(m.range); }
    add(from, tag.length);
    return r;
}
// Of an album's tracks or a set's discs: each name once, "" if there is none.
static NSString *joinLabels(NSArray<NSString *> *tags) {
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSMutableArray<NSString *> *r = [NSMutableArray array];
    for (NSString *t in tags) for (NSValue *v in labelNames(t)) {
        NSString *name = [t substringWithRange:v.rangeValue], *key = plain(name);
        if ([seen containsObject:key]) continue;
        [seen addObject:key];
        [r addObject:[name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]];
    }
    return [r componentsJoinedByString:@"; "];
}

// "7.1.4" stays together, as " 7 1 4".
static NSArray<NSString *> *searchWords(NSString *text) {
    NSMutableArray *r = [NSMutableArray array];
    for (NSString *w in [text componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]) {
        NSString *p = plain(w);
        if (!p.length) continue;
        // Chinese and Japanese have no spaces between words: found anywhere.
        [r addObject:[p characterAtIndex:1] >= 0x2E80 ? [p substringFromIndex:1] : p];
    }
    return r;
}
static BOOL has(NSString *plainText, NSString *word) { return [plainText rangeOfString:word options:NSLiteralSearch].location != NSNotFound; }

@implementation LibraryAlbum {
    NSArray<LibraryAlbum *> *_set;
    NSString *_plainHead;                  // for searching, made when first needed
    NSArray<NSString *> *_plainTracks;
}
- (void)preparePlain {
    if (_plainHead) return;
    NSMutableArray *head = [NSMutableArray arrayWithObject:plain(_title)], *t = [NSMutableArray array];
    // Composers that differ are searched with their tracks, so that these are found and marked.
    NSString *common = commonComposer(_composers, nil);
    BOOL each = !common && _composers.count == _tracks.count;
    for (NSString *s in @[_artist ?: @"", _year ?: @"", _label ?: @"", _format ?: @"", common ?: @"", _composer ?: @""]) [head addObject:plain(s)];
    for (NSUInteger i = 0; i < _tracks.count; i++) [t addObject:each ? [@[plain(_tracks[i]), plain(_composers[i])] componentsJoinedByString:@"\n"] : plain(_tracks[i])];
    _plainTracks = t;
    _plainHead = [head componentsJoinedByString:@"\n"];
}
- (BOOL)matches:(NSArray<NSString *> *)words {
    [self preparePlain];
    for (NSString *w in words) {
        BOOL any = has(_plainHead, w);
        for (NSUInteger i = 0; !any && i < _plainTracks.count; i++) any = has(_plainTracks[i], w);
        if (!any) return NO;
    }
    return YES;
}
- (NSIndexSet *)tracksMatching:(NSString *)text {
    [self preparePlain];
    NSMutableArray<NSString *> *missing = [NSMutableArray array];
    for (NSString *w in searchWords(text)) if (!has(_plainHead, w)) [missing addObject:w];
    return [self tracksWith:missing];
}
- (nullable NSString *)matchFor:(NSString *)text {
    NSIndexSet *found = [self tracksMatching:text];
    if (!found.count) return nil;
    NSUInteger i = found.firstIndex;
    NSString *title = plain(_tracks[i]);
    for (NSString *w in searchWords(text))
        if (!has(_plainHead, w) && has(title, w)) return found.count > 1 ? [NSString stringWithFormat:@"%@  +%lu", _tracks[i], (unsigned long)found.count - 1] : _tracks[i];
    return _composers[i];
}
- (NSIndexSet *)everyTrackMatching:(NSString *)text {
    NSMutableIndexSet *r = [[self tracksMatching:text] mutableCopy];
    NSArray<NSString *> *words = searchWords(text);
    for (NSUInteger i = 0; words.count && i < _plainTracks.count; i++) {
        BOOL all = YES;
        for (NSString *w in words) all &= has(_plainTracks[i], w);
        if (all) [r addIndex:i];
    }
    return r;
}
- (NSIndexSet *)allTracksMatching:(NSString *)text {
    NSIndexSet *r = [self everyTrackMatching:text];
    return r.count < _plainTracks.count ? r : [NSIndexSet indexSet];
}
- (NSUInteger)firstTrackMatching:(NSString *)text { return [self everyTrackMatching:text].firstIndex; }
- (NSIndexSet *)tracksWith:(NSArray<NSString *> *)missing {
    NSMutableIndexSet *all = [NSMutableIndexSet indexSet], *some = [NSMutableIndexSet indexSet];
    for (NSUInteger i = 0; missing.count && i < _plainTracks.count; i++) {
        NSUInteger n = 0;
        for (NSString *w in missing) n += has(_plainTracks[i], w);
        if (n) [some addIndex:i];
        if (n == missing.count) [all addIndex:i];
    }
    return all.count ? all : some;   // some: the words are in different tracks
}
- (NSArray<LibraryAlbum *> *)discs { return _set ?: @[self]; }
- (void)setDiscs:(NSArray<LibraryAlbum *> *)d { _set = d; }
// Names known only for a whole album with tracks don't count: they don't say who wrote what.
- (nullable NSString *)composerOfAll {
    if (!_set) return commonComposer(_composers, _tracks.count ? nil : _composer);
    NSMutableArray<NSString *> *each = [NSMutableArray array];
    for (LibraryAlbum *d in _set) [each addObject:d.composerOfAll ?: @""];
    return commonComposer(each, nil);
}
- (nullable instancetype)initWithDictionary:(NSDictionary *)d {
    if (!(self = [super init])) return nil;
    NSString *(^str)(NSString *) = ^NSString *(NSString *k) { return [d[k] isKindOfClass:NSString.class] ? d[k] : nil; };
    _path = str(@"path"); _folder = str(@"folder"); _title = str(@"title"); _signature = str(@"signature");
    if (!_path || !_folder || !_title || !_signature) return nil;
    _paths = [d[@"paths"] isKindOfClass:NSArray.class] ? d[@"paths"] : @[_path];
    NSString *(^quad)(NSString *) = ^NSString *(NSString *s) { return [s hasPrefix:@"quad ·"] ? [@"Quad" stringByAppendingString:[s substringFromIndex:4]] : s; };
    _format = quad(str(@"format")); _details = quad(str(@"details"));   // in lower case until 2026-12-28
    _channels = [d[@"channels"] integerValue]; _rate = [d[@"rate"] integerValue]; _bits = [d[@"bits"] integerValue];
    _artist = spacedNames(str(@"artist")); _year = str(@"year"); _thumb = str(@"thumb"); _poster = str(@"poster");
    _asked = [d[@"asked"] isKindOfClass:NSDate.class] ? d[@"asked"] : nil;
    _tracks = [d[@"tracks"] isKindOfClass:NSArray.class] ? d[@"tracks"] : @[];
    _starts = [d[@"starts"] isKindOfClass:NSArray.class] ? d[@"starts"] : @[];
    _readComposers = [d[@"composers"] isKindOfClass:NSArray.class];
    _composers = _readComposers ? d[@"composers"] : @[];
    _composer = str(@"composer");
    _readLabel = str(@"label") != nil;
    _label = str(@"label").length ? str(@"label") : nil;
    _namedCover = [d[@"namedCover"] boolValue];
    // Only these can have been read wrongly: the others needn't be read again.
    _allTagNames = [d[@"allTagNames"] boolValue] || !([_details containsString:@"WavPack"] || [_artist isEqualToString:@"Various Artists"]);
    _duration = [d[@"duration"] doubleValue];
    _date = [d[@"date"] isKindOfClass:NSDate.class] ? d[@"date"] : NSDate.distantPast;
    return self;
}
- (NSDictionary *)dictionary {
    NSMutableDictionary *d = [@{ @"path": _path, @"folder": _folder, @"title": _title, @"signature": _signature,
                                 @"tracks": _tracks, @"duration": @(_duration), @"date": _date } mutableCopy];
    d[@"artist"] = _artist; d[@"year"] = _year; d[@"thumb"] = _thumb; d[@"format"] = _format; d[@"poster"] = _poster; d[@"asked"] = _asked;
    if (_starts.count) d[@"starts"] = _starts;
    if (_readComposers) d[@"composers"] = _composers;   // also if none were found: not to be read again
    d[@"composer"] = _composer;
    if (_readLabel) d[@"label"] = _label ?: @"";   // likewise
    if (_namedCover) d[@"namedCover"] = @YES;
    if (_allTagNames) d[@"allTagNames"] = @YES;
    if (_details) { d[@"details"] = _details; d[@"channels"] = @(_channels); d[@"rate"] = @(_rate); d[@"bits"] = @(_bits); }
    return d;
}
@end

BOOL samePath(NSString *a, NSString *b) { return a && b && [a compare:(NSString *_Nonnull)b] == NSOrderedSame; }   // not literal

static BOOL isWithin(NSString *path, NSString *folder) {
    return [path isEqualToString:folder] || [path hasPrefix:[folder hasSuffix:@"/"] ? folder : [folder stringByAppendingString:@"/"]];
}

static NSString *sha(NSString *s) {
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t h[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(d.bytes, (CC_LONG)d.length, h);
    NSMutableString *r = [NSMutableString string];
    for (int i = 0; i < 16; i++) [r appendFormat:@"%02x", h[i]];
    return r;
}

// "The Beatles" under B.
static NSString *sortName(NSString *s) {
    return s.length > 4 && [s.lowercaseString hasPrefix:@"the "] ? [s substringFromIndex:4] : s ?: @"";
}

// descending: only what is sorted by; an artist's albums stay in order of their years.
static NSArray<LibraryAlbum *> *sorted(NSArray<LibraryAlbum *> *a, LibraryOrder order, BOOL descending) {
    return [a sortedArrayUsingComparator:^NSComparisonResult(LibraryAlbum *x, LibraryAlbum *y) {
        NSComparisonResult r = NSOrderedSame;
        if (order == LibraryByTitle) r = [sortName(x.title) localizedStandardCompare:sortName(y.title)];
        if (order == LibraryByYear) r = [x.year ?: @"9999" compare:y.year ?: @"9999"];   // unknown: last
        if (order == LibraryByDate) r = [x.date compare:y.date];
        if (order == LibraryByArtist) r = [sortName(x.artist) localizedStandardCompare:sortName(y.artist)];
        if (descending && !(order == LibraryByYear && !x.year != !y.year)) r = -r;   // unknown years stay last
        if (!r) r = [sortName(x.artist) localizedStandardCompare:sortName(y.artist)];
        if (!r) r = [x.year ?: @"" compare:y.year ?: @""];
        if (!r) r = [x.title localizedStandardCompare:y.title];
        return r ?: [x.path compare:y.path];
    }];
}

// "Late Quartets (Disc 2)" -> "Late Quartets"
static NSString *withoutDisc(NSString *title) {
    NSRange r = [title rangeOfString:@"[ ,_-]*[(\\[]?\\b(disc|disk|cd)[ _.-]*\\d+[)\\]]?$" options:NSRegularExpressionSearch | NSCaseInsensitiveSearch];
    return r.location == NSNotFound || r.location == 0 ? title : [title substringToIndex:r.location];
}

// Of a disc's folder: "Album (5.1) CD 2" -> 2, and "album (5.1) " in `rest`.
static NSInteger discNumber(NSString *folder, NSString **rest) {
    NSString *n = folder.lastPathComponent;
    NSRegularExpression *e = [NSRegularExpression regularExpressionWithPattern:@"(?:\\b|_)(?:disc|disk|cd)[ _.-]*(\\d+)|^(\\d{1,2})$" options:NSRegularExpressionCaseInsensitive error:nil];
    NSTextCheckingResult *m = [e firstMatchInString:n options:0 range:NSMakeRange(0, n.length)];
    *rest = m ? [n stringByReplacingCharactersInRange:m.range withString:@""].lowercaseString : n.lowercaseString;
    if (!m) return 0;
    NSRange r = [m rangeAtIndex:1].location != NSNotFound ? [m rangeAtIndex:1] : [m rangeAtIndex:2];
    return [n substringWithRange:r].integerValue;
}
static BOOL repeatsDisc(NSArray<LibraryAlbum *> *set) {
    NSMutableSet *seen = [NSMutableSet set];
    for (LibraryAlbum *a in set) {
        NSString *rest;
        NSNumber *n = @(discNumber(a.folder, &rest));
        if ([seen containsObject:n]) return YES;
        [seen addObject:n];
    }
    return NO;
}
// Two discs 1 are two editions side by side: told apart by format, else by what else is in the folders' names.
static NSArray<NSArray<LibraryAlbum *> *> *editionsOf(NSArray<LibraryAlbum *> *set) {
    NSArray<NSArray<LibraryAlbum *> *> *r = @[set];
    for (int by = 0; by < 2; by++) {
        NSMutableArray *next = [NSMutableArray array];
        for (NSArray<LibraryAlbum *> *s in r) {
            if (!repeatsDisc(s)) { [next addObject:s]; continue; }
            NSMutableDictionary<NSString *, NSMutableArray *> *parts = [NSMutableDictionary dictionary];
            for (LibraryAlbum *a in s) {
                NSString *rest;
                discNumber(a.folder, &rest);
                NSString *key = by ? rest : a.format ?: @"";
                if (!parts[key]) parts[key] = [NSMutableArray array];
                [parts[key] addObject:a];
            }
            [next addObjectsFromArray:parts.allValues];
        }
        r = next;
    }
    return r;
}

NSArray<NSString *> *bookletsOf(LibraryAlbum *album) {
    NSMutableOrderedSet<NSString *> *folders = [NSMutableOrderedSet orderedSetWithObject:album.folder];
    for (LibraryAlbum *d in album.discs) [folders addObject:d.folder];
    if (album.paths.count == 1 && isDiscFolder(album.folder)) [folders addObject:album.folder.stringByDeletingLastPathComponent];   // the only disc listed of a set
    NSMutableArray<NSString *> *r = [NSMutableArray array];
    for (NSString *f in folders)
        for (NSString *n in [[NSFileManager.defaultManager contentsOfDirectoryAtPath:f error:nil] sortedArrayUsingSelector:@selector(localizedStandardCompare:)])
            if (![n hasPrefix:@"."] && [n.pathExtension.lowercaseString isEqualToString:@"pdf"] && [n.lowercaseString containsString:@"booklet"])
                [r addObject:[f stringByAppendingPathComponent:n]];
    return r;
}

// The discs of a set lie in folders of their own, side by side, with the same album title: shown as one.
// They stay separate in the index, so that a scan reads only a disc that changed.
static NSArray<LibraryAlbum *> *joinDiscs(NSArray<LibraryAlbum *> *all) {
    NSMutableDictionary<NSString *, NSMutableArray<LibraryAlbum *> *> *sets = [NSMutableDictionary dictionary];
    NSMutableArray<LibraryAlbum *> *r = [NSMutableArray array];
    for (LibraryAlbum *a in all) {
        if (!isDiscFolder(a.folder)) { [r addObject:a]; continue; }
        NSString *key = [@[a.folder.stringByDeletingLastPathComponent, withoutDisc(a.title).lowercaseString] componentsJoinedByString:@"\n"];
        if (!sets[key]) sets[key] = [NSMutableArray array];
        [sets[key] addObject:a];
    }
    for (NSArray<LibraryAlbum *> *discsFound in sets.allValues) for (NSArray<LibraryAlbum *> *set in editionsOf(discsFound)) {
        if (set.count == 1) { [r addObject:set[0]]; continue; }
        NSArray<LibraryAlbum *> *discs = [set sortedArrayUsingComparator:^NSComparisonResult(LibraryAlbum *x, LibraryAlbum *y) { return [x.path localizedStandardCompare:y.path]; }];
        NSMutableDictionary *d = [discs[0].dictionary mutableCopy];
        NSMutableArray *tracks = [NSMutableArray array], *composers = [NSMutableArray array];
        NSMutableOrderedSet *names = [NSMutableOrderedSet orderedSet];
        NSMutableSet *artists = [NSMutableSet set], *years = [NSMutableSet set];
        NSMutableArray<NSString *> *labels = [NSMutableArray array];
        double secs = 0; NSDate *newest = NSDate.distantPast;
        for (LibraryAlbum *a in discs) {
            [tracks addObjectsFromArray:a.tracks];
            for (NSUInteger i = 0; i < a.tracks.count; i++) [composers addObject:a.composers.count == a.tracks.count ? a.composers[i] : @""];
            if (a.composer) [names addObject:a.composer];
            if (a.artist) [artists addObject:a.artist];
            if (a.year) [years addObject:a.year];
            if (a.label) [labels addObject:a.label];
            if (!d[@"thumb"]) d[@"thumb"] = a.thumb;
            secs += a.duration; newest = [newest laterDate:a.date];
        }
        d[@"title"] = withoutDisc(discs[0].title);
        d[@"folder"] = discs[0].folder.stringByDeletingLastPathComponent;
        d[@"paths"] = [discs valueForKey:@"path"];
        d[@"starts"] = nil;
        d[@"composers"] = composers;
        d[@"composer"] = names.count ? [names.array componentsJoinedByString:@", "] : nil;
        d[@"tracks"] = tracks; d[@"duration"] = @(secs); d[@"date"] = newest;
        d[@"artist"] = artists.count > 1 ? @"Various Artists" : artists.anyObject;
        d[@"year"] = years.count == 1 ? years.anyObject : nil;
        d[@"label"] = joinLabels(labels);
        LibraryAlbum *whole = [[LibraryAlbum alloc] initWithDictionary:d];
        whole.discs = discs;
        [r addObject:whole];
    }
    return r;
}

// ---------------------------------------------------------------------------
// One pass over the folders, on the scan queue. Works on copies and touches nothing else.
@interface LibraryScan : NSObject {
@public
    LibraryKind kind;
    NSArray<NSString *> *roots;
    NSArray<LibraryAlbum *> *known;
    NSString *thumbDir;
    Posters *posters;                        // nil: not wanted
    void (^onFound)(LibraryAlbum *);         // read just now (new or changed)
    atomic_bool stop;                        // set from outside: the result is no longer wanted
    NSMutableDictionary<NSString *, LibraryAlbum *> *result;   // by path
    NSMutableArray<NSString *> *offline;     // roots
    NSMutableArray<LibraryProblem *> *problems;
}
- (void)run;
@end

@implementation LibraryScan {
    NSMutableDictionary<NSString *, NSMutableArray<LibraryAlbum *> *> *_knownIn;   // by folder
    NSMutableArray<dispatch_block_t> *_jobs; // albums or films to read
    int _why;                                // errno of the last folder that couldn't be listed
}

- (void)run {
    result = [NSMutableDictionary dictionary]; offline = [NSMutableArray array]; problems = [NSMutableArray array];
    _knownIn = [NSMutableDictionary dictionary];
    for (LibraryAlbum *a in known) {
        if (!_knownIn[a.folder]) _knownIn[a.folder] = [NSMutableArray array];
        [_knownIn[a.folder] addObject:a];
    }
    _jobs = [NSMutableArray array];
    for (NSString *r in roots) if (![self walk:r isRoot:YES]) { [offline addObject:r]; [self keepBelow:r]; }
    [self runJobs];
    [problems sortUsingComparator:^NSComparisonResult(LibraryProblem *a, LibraryProblem *b) { return [a.text localizedStandardCompare:b.text]; }];
    for (NSString *r in roots) {   // else nothing would say why adding it changed nothing
        BOOL any = [offline containsObject:r];
        for (LibraryAlbum *a in result.allValues) if (any || (any = isWithin(a.folder, r))) break;
        if (!any && !atomic_load(&stop)) [problems addObject:[LibraryProblem at:r name:r reason:kind == LibraryMovies ? @"no films found" : @"no albums found"]];
    }
    if (posters && !atomic_load(&stop)) {
        for (LibraryAlbum *a in result.allValues) if ([self wantsPoster:a]) {
            dispatch_block_t job = ^{ [self findPoster:a]; };
            [_jobs addObject:job];
        }
        [self runJobs];
        if (posters.trouble) [problems addObject:[LibraryProblem at:nil name:nil reason:posters.trouble]];
    }
}
// Several at once, as most of the time is waiting for the share or the network.
- (void)runJobs {
    dispatch_semaphore_t slots = dispatch_semaphore_create(4);
    dispatch_group_t group = dispatch_group_create();
    for (dispatch_block_t job in _jobs) {
        dispatch_semaphore_wait(slots, DISPATCH_TIME_FOREVER);
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @autoreleasepool { if (!atomic_load(&self->stop)) job(); }
            dispatch_semaphore_signal(slots);
        });
    }
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    [_jobs removeAllObjects];   // they hold on to this object
}

- (BOOL)wantsPoster:(LibraryAlbum *)a {
    if (a.poster) return access(a.poster.fileSystemRepresentation, R_OK) != 0;
    return !a.asked || -a.asked.timeIntervalSinceNow > kAskAgain;
}
// On any thread.
- (void)findPoster:(LibraryAlbum *)a {
    NSMutableDictionary *d = [a.dictionary mutableCopy];
    d[@"poster"] = nil;
    NSImageRep *own = a.thumb ? [NSImageRep imageRepWithContentsOfFile:a.thumb] : nil;
    if (own.pixelsHigh > own.pixelsWide * 1.2) d[@"asked"] = NSDate.distantFuture;   // it has a poster of its own
    else {
        BOOL answered; NSString *year;
        NSData *im = [posters posterForTitle:a.title year:a.year found:&year answered:&answered];
        if (!answered || atomic_load(&stop)) return;
        d[@"asked"] = NSDate.date;
        if (im) d[@"poster"] = [self saveThumb:im name:[a.signature stringByAppendingString:@"-poster"]];
        if (!a.year) d[@"year"] = year;
    }
    LibraryAlbum *n = [[LibraryAlbum alloc] initWithDictionary:d];
    @synchronized (self) { result[a.path] = n; }
    onFound(n);
}

// A folder that can't be read now may be fine later: what was in it stays listed.
- (void)keepBelow:(NSString *)folder {
    for (LibraryAlbum *a in known) if (isWithin(a.folder, folder) && !result[a.path]) result[a.path] = a;
}

// NO if the folder can't be listed. Files are only looked at (stat) in folders with music:
// one request per file adds up on a share. Symbolic links aren't followed, they may lead in circles.
- (BOOL)walk:(NSString *)folder isRoot:(BOOL)isRoot {
    if (atomic_load(&stop)) return YES;
    DIR *d = opendir(folder.fileSystemRepresentation);
    if (!d) { _why = errno; return NO; }
    NSMutableArray<NSString *> *subs = [NSMutableArray array], *files = [NSMutableArray array];
    BOOL media = NO;
    struct dirent *e;
    for (errno = 0; (e = readdir(d)); errno = 0) {
        if (e->d_name[0] == '.') continue;
        NSString *n = [NSFileManager.defaultManager stringWithFileSystemRepresentation:e->d_name length:strlen(e->d_name)];
        if (!n) continue;
        int type = e->d_type;
        if (type == DT_UNKNOWN) {   // some file systems don't tell
            struct stat s;
            if (fstatat(dirfd(d), e->d_name, &s, AT_SYMLINK_NOFOLLOW) == 0) type = S_ISDIR(s.st_mode) ? DT_DIR : S_ISREG(s.st_mode) ? DT_REG : DT_LNK;
        }
        if (type == DT_DIR) [subs addObject:n];
        else if (type == DT_REG) { [files addObject:n]; if (kind == LibraryMovies ? isFilmFile(n) : isMusicFile(n) || [SACDisc isImage:n]) media = YES; }
    }
    _why = errno;
    closedir(d);
    if (_why) return NO;
    // An empty mount point looks like an empty folder; don't forget everything because of it.
    if (isRoot && !subs.count && !files.count) return NO;
    if (media && kind == LibraryMovies) [self readFilmsIn:folder files:files];
    else if (media) [self readAlbumsIn:folder files:files];
    for (NSString *n in subs) {
        @autoreleasepool {
            NSString *p = [folder stringByAppendingPathComponent:n];
            if ([self walk:p isRoot:NO]) continue;
            [problems addObject:[LibraryProblem at:p name:n reason:[NSString stringWithFormat:@"the folder can't be read (%s)", strerror(_why)]]];
            [self keepBelow:p];
        }
    }
    return YES;
}

static BOOL isMusicFile(NSString *name) { return [albumFileTypes() containsObject:name.pathExtension.lowercaseString]; }

static NSString *fileSignature(NSString *path, struct stat *s) {
    memset(s, 0, sizeof *s);
    stat(path.fileSystemRepresentation, s);
    return [NSString stringWithFormat:@"%@|%lld|%ld.%ld\n", path.lastPathComponent, (long long)s->st_size, s->st_mtimespec.tv_sec, s->st_mtimespec.tv_nsec];
}

// Every file is a film of its own.
- (void)readFilmsIn:(NSString *)folder files:(NSArray<NSString *> *)files {
    NSMutableArray<NSString *> *films = [NSMutableArray array], *images = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSString *> *sigs = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSDate *> *dates = [NSMutableDictionary dictionary];
    for (NSString *n in files) {
        if ([@[@"jpg", @"jpeg", @"png"] containsObject:n.pathExtension.lowercaseString]) [images addObject:n];
        if (!isFilmFile(n)) continue;
        struct stat s;
        NSString *sig = fileSignature([folder stringByAppendingPathComponent:n], &s);
        if (isFilmExtra(n, s.st_size)) continue;
        [films addObject:n];
        sigs[n] = sig;
        dates[n] = [NSDate dateWithTimeIntervalSince1970:s.st_mtimespec.tv_sec];
    }
    const BOOL alone = films.count == 1 && ![roots containsObject:folder];
    for (NSString *n in films) {
        NSString *path = [folder stringByAppendingPathComponent:n];
        // Among many films only an image with the film's own name counts.
        NSArray *mine = alone ? images : [images filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSString *i, NSDictionary *b) {
            return [i.stringByDeletingPathExtension isEqualToString:n.stringByDeletingPathExtension]; }]];
        NSString *poster = posterFor(n, mine), *sig = sigs[n];
        struct stat s;
        if (poster) { poster = [folder stringByAppendingPathComponent:poster]; sig = [sig stringByAppendingString:fileSignature(poster, &s)]; }
        NSString *signature = sha([path stringByAppendingFormat:@"\n%@", sig]);
        LibraryAlbum *old = nil;
        for (LibraryAlbum *a in _knownIn[folder]) if ([a.path isEqualToString:path]) old = a;
        if ([old.signature isEqualToString:signature] && (!old.thumb || access(old.thumb.fileSystemRepresentation, R_OK) == 0)) { result[path] = old; continue; }
        dispatch_block_t job = ^{ [self readFilm:path alone:alone poster:poster date:dates[n] signature:signature old:old]; };
        [_jobs addObject:job];   // until run is done with them
    }
}

// On any thread.
- (void)readFilm:(NSString *)path alone:(BOOL)alone poster:(nullable NSString *)poster date:(NSDate *)date signature:(NSString *)signature old:(nullable LibraryAlbum *)old {
    Film *f = [Film filmWithPath:path still:poster == nil];
    if (atomic_load(&stop)) return;
    LibraryAlbum *a = nil;
    if (f) {
        NSString *year = nil, *title = filmTitle(path, alone, &year);
        NSMutableDictionary *d = [@{ @"path": path, @"folder": path.stringByDeletingLastPathComponent, @"title": title, @"tracks": @[], @"duration": @(f.duration),
                                     @"date": date, @"signature": signature } mutableCopy];
        d[@"year"] = year;
        if (f.format.length) d[@"format"] = f.format;
        NSData *image = poster ? [NSData dataWithContentsOfFile:poster] : f.cover;
        d[@"thumb"] = image ? [self saveThumb:image name:signature] : f.still ? [self saveImage:f.still name:signature pixels:kStillPixels] : nil;
        if (f.incomplete || (poster && !image)) d[@"signature"] = readAgain(signature);
        a = [[LibraryAlbum alloc] initWithDictionary:d];
    }
    @synchronized (self) {
        if (a) result[path] = a;
        else {
            [problems addObject:[LibraryProblem at:path name:path.lastPathComponent reason:@"could not be read, or has no video"]];
            if (old) result[path] = old;
        }
    }
    if (a) onFound(a);
}

- (void)readAlbumsIn:(NSString *)folder files:(NSArray<NSString *> *)files {
    NSMutableString *sig = [NSMutableString string], *text = [NSMutableString string];
    NSDate *newest = NSDate.distantPast;     // audio file
    NSMutableSet<NSString *> *cues = [NSMutableSet set];
    NSMutableArray<NSString *> *images = [NSMutableArray array];   // of SACDs
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *byType = [NSMutableDictionary dictionary];
    for (NSString *t in albumFileTypes()) byType[t] = [NSMutableArray array];
    NSSet *matter = [NSSet setWithArray:[albumFileTypes() arrayByAddingObjectsFromArray:@[@"cue", @"jpg", @"jpeg", @"png"]]];
    BOOL named = NO;
    for (NSString *n in [files sortedArrayUsingSelector:@selector(compare:)]) {
        named |= isCoverName(n);
        NSString *ext = n.pathExtension.lowercaseString;
        struct stat s;
        if ([SACDisc isImage:n]) [images addObject:n];
        if ([n isEqualToString:@"album.txt"]) [text appendString:fileSignature([folder stringByAppendingPathComponent:n], &s)];
        if (![matter containsObject:ext] && !isCoverName(n)) continue;
        [sig appendString:fileSignature([folder stringByAppendingPathComponent:n], &s)];
        if (isMusicFile(n)) {
            [byType[ext] addObject:n];
            newest = [newest laterDate:[NSDate dateWithTimeIntervalSince1970:s.st_mtimespec.tv_sec]];
        }
        if ([ext isEqualToString:@"cue"]) [cues addObject:n.stringByDeletingPathExtension];
    }
    // Files with a cue sheet are albums of their own; otherwise the files are the tracks of one.
    // Different types side by side are taken to be the same music (as in albumInFolder:).
    // The type with the most files, as there; but a WavPack file with a cue sheet is the album, whatever lies beside it.
    NSMutableArray<NSString *> *wvs = byType[@"wv"];
    BOOL sheet = NO;
    for (NSString *n in wvs) sheet |= [cues containsObject:n.stringByDeletingPathExtension];
    for (NSString *t in albumFileTypes()) if (!sheet && byType[t].count > wvs.count) wvs = byType[t];
    if (!wvs.count) {   // as in albumInFolder:, an image counts only without other files
        if (images.count > 1) {
            [problems addObject:[LibraryProblem at:folder name:folder.lastPathComponent reason:[NSString stringWithFormat:@"%lu disc images in one folder; each needs a folder of its own", (unsigned long)images.count]]];
            return;
        }
        struct stat s;
        [sig appendString:fileSignature([folder stringByAppendingPathComponent:images[0]], &s)];
        newest = [NSDate dateWithTimeIntervalSince1970:s.st_mtimespec.tv_sec];
        wvs = images;
    }
    BOOL own = wvs.count == 1;
    for (NSString *n in wvs) if ([cues containsObject:n.stringByDeletingPathExtension]) own = YES;
    if (!own) [sig appendString:text];   // composers; not read for single files
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    if (own) for (NSString *n in wvs) [paths addObject:[folder stringByAppendingPathComponent:n]];
    else [paths addObject:folder];
    for (NSString *p in paths) {
        if (atomic_load(&stop)) return;
        NSString *signature = sha([p stringByAppendingFormat:@"\n%@", sig]);
        LibraryAlbum *old = nil;
        for (LibraryAlbum *a in _knownIn[folder]) if ([a.path isEqualToString:p]) old = a;
        BOOL thumbThere = !old.thumb || access(old.thumb.fileSystemRepresentation, R_OK) == 0;
        if ([old.signature isEqualToString:signature] && thumbThere && old.starts.count == old.tracks.count && old.readComposers && old.details && old.readLabel && old.allTagNames && (old.namedCover || !named)) { result[p] = old; continue; }
        dispatch_block_t job = ^{
            NSString *problem = nil;
            LibraryAlbum *a = own ? [self readFile:p folder:folder date:newest signature:signature problem:&problem]
                                  : [self readFolder:p date:newest signature:signature problem:&problem];
            if (atomic_load(&self->stop)) return;
            @synchronized (self) {
                if (a) self->result[p] = a;
                else {
                    [self->problems addObject:[LibraryProblem at:p name:p.lastPathComponent reason:problem]];
                    if (old) self->result[p] = old;   // perhaps a copy still under way
                }
            }
            if (a) self->onFound(a);
        };
        [_jobs addObject:job];
    }
    if (_jobs.count >= 16) [self runJobs];   // not only at the end: listing a large library takes a while
}

static NSString *codecOf(AlbumPart *p) { return p->codec == AV_CODEC_ID_WAVPACK ? @"WavPack" : p->codec == AV_CODEC_ID_FLAC ? @"FLAC" : @"WAV"; }
static NSString *layoutOf(AlbumPart *p) { return !p->heights ? layoutBrief(&p->layout) : p->layout.nb_channels == 10 ? @"5.1.4" : @"7.1.4"; }
// "44.1, 88.2 and 96"
static NSString *listed(NSArray<NSString *> *a) {
    if (a.count < 2) return a.firstObject ?: @"";
    return [NSString stringWithFormat:@"%@ and %@", [[a subarrayWithRange:NSMakeRange(0, a.count - 1)] componentsJoinedByString:@", "], a.lastObject];
}
// Of an album whose tracks have different formats, from the first track of each stretch: "5.1 · 44.1 and 96 kHz",
// with details "5.1 · FLAC · 44.1 and 96 kHz · 24-bit". They are all of one file type.
static NSString *mixedFormat(NSArray<AlbumPart *> *firsts, BOOL details) {
    NSMutableOrderedSet<NSString *> *layouts = [NSMutableOrderedSet orderedSet];
    NSMutableSet<NSNumber *> *rates = [NSMutableSet set], *bits = [NSMutableSet set];
    const BOOL dsd = firsts[0]->dsf.bitRate > 0;
    for (AlbumPart *p in firsts) {
        [layouts addObject:layoutOf(p)];
        [rates addObject:@(dsd ? dsdMultiple(p->dsf.bitRate) : p->rate)];
        if (p->bits > 0) [bits addObject:@(p->bits)];
    }
    NSArray<NSString *> *(^text)(NSSet<NSNumber *> *, NSString *, double) = ^(NSSet<NSNumber *> *s, NSString *form, double by) {
        NSMutableArray *r = [NSMutableArray array];
        for (NSNumber *n in [s.allObjects sortedArrayUsingSelector:@selector(compare:)]) [r addObject:[NSString stringWithFormat:form, n.doubleValue / by]];
        return r;
    };
    NSMutableArray *f = [NSMutableArray arrayWithObject:listed(layouts.array)];
    if (dsd) { [f addObject:listed(text(rates, @"DSD%.0f", 1))]; return [f componentsJoinedByString:@" · "]; }
    if (details) [f addObject:codecOf(firsts[0])];
    [f addObject:[listed(text(rates, @"%.4g", 1000)) stringByAppendingString:@" kHz"]];
    if (details && bits.count) [f addObject:[listed(text(bits, @"%.0f", 1)) stringByAppendingString:@"-bit"]];
    return [f componentsJoinedByString:@" · "];
}
static NSString *formatOf(AlbumPart *p) {
    if (p->dsf.bitRate) return [NSString stringWithFormat:@"%@ · DSD%d", layoutBrief(&p->layout), dsdMultiple(p->dsf.bitRate)];
    return [NSString stringWithFormat:@"%@ · %.4g kHz", layoutOf(p), p->rate / 1000.0];
}
// In the order of the player's format line (describeBrief in Segmenter.m).
static NSString *detailsOf(AlbumPart *p) {
    if ([SACDisc isImage:p->path]) return [layoutBrief(&p->layout) stringByAppendingString:@" · SACD · DSD64"];
    if (p->dsf.bitRate) return formatOf(p);
    NSString *codec = codecOf(p), *f = formatOf(p);
    NSUInteger i = [f rangeOfString:@" · "].location;
    NSString *s = [NSString stringWithFormat:@"%@ · %@%@", [f substringToIndex:i], codec, [f substringFromIndex:i]];
    return p->bits > 0 ? [s stringByAppendingFormat:@" · %d-bit", p->bits] : s;
}

- (nullable LibraryAlbum *)readFile:(NSString *)path folder:(NSString *)folder date:(NSDate *)newest signature:(NSString *)signature problem:(NSString **)problem {
    if ([SACDisc isImage:path]) return [self readImage:path folder:folder date:newest signature:signature problem:problem];
    AlbumPart *p = probePart(path);
    AVFormatContext *f = NULL;
    if (!p || avformat_open_input(&f, path.fileSystemRepresentation, NULL, NULL) < 0) { *problem = @"could not be read"; return nil; }
    LibraryAlbum *r = nil;
    {
        FileTags *t = [[FileTags alloc] initWithFormat:f path:path];
        BOOL unread;
        CueSheet *c = [CueSheet sheetBesideAudio:path unread:&unread];
        if (unread) signature = readAgain(signature);
        double secs = p->count / (double)p->rate;
        NSString *tag = c.composer ?: t.composer;
        NSArray<NSString *> *composers = trackComposers(c.tracks ?: @[], tag);
        r = [self albumWith:path folder:folder date:newest title:c.title ?: t.album ?: t.title ?: path.lastPathComponent.stringByDeletingPathExtension
                     artist:c.performer ?: t.albumArtist year:c.year ?: t.year label:c.label ?: t.label
                     tracks:[c.tracks valueForKey:@"title"] ?: @[] starts:[c.tracks valueForKey:@"start"] ?: @[] composers:composers composer:composers.count ? nil : composerNames(tag) duration:secs part:p cover:t.coverArt signature:signature];
    }
    avformat_close_input(&f);
    return r;
}

// Names, year and composers as in the player (Segmenter.m).
- (nullable LibraryAlbum *)readImage:(NSString *)path folder:(NSString *)folder date:(NSDate *)newest signature:(NSString *)signature problem:(NSString **)problem {
    NSString *message = nil;
    SACDisc *disc = [SACDisc discAtPath:path message:&message];
    AVFormatContext *f = [disc newFormat];
    if (!f) { *problem = message ?: @"could not be read"; return nil; }
    FileTags *t = [[FileTags alloc] initWithFormat:f path:path];
    AlbumPart *p = [AlbumPart new];
    p->path = path;
    p->rate = disc.rate;
    p->dsf.bitRate = 2822400;   // DSD64, as every SACD
    av_channel_layout_copy(&p->layout, &f->streams[0]->codecpar->ch_layout);
    avformat_free_context(f);
    BOOL unread;
    CueSheet *c = [CueSheet sheetBesideAudio:path unread:&unread];
    if (unread || disc.readFailed) signature = readAgain(signature);
    NSString *artist = c.performer ?: t.albumArtist;
    NSArray<MediaTrack *> *tracks = [disc tracksNamedBy:c artist:artist];
    NSArray<NSString *> *composers = trackComposers(tracks, c.composer);
    return [self albumWith:path folder:folder date:newest title:c.title ?: t.album ?: path.lastPathComponent.stringByDeletingPathExtension
                    artist:artist year:c.year ?: t.year ?: folderYear(folder) ?: disc.year label:c.label
                    tracks:[tracks valueForKey:@"title"] starts:[tracks valueForKey:@"start"] composers:composers composer:composers.count ? nil : composerNames(c.composer)
                  duration:disc.samples / (double)disc.rate part:p cover:t.coverArt signature:signature];
}

- (nullable LibraryAlbum *)readFolder:(NSString *)folder date:(NSDate *)newest signature:(NSString *)signature problem:(NSString **)problem {
    NSString *single = nil, *message = nil;
    Album *al = [Album albumInFolder:folder single:&single message:&message];   // the check that opening it makes, too
    if (!al) { *problem = message ?: @"could not be read"; return nil; }
    AlbumPart *p = al.parts[0];
    NSMutableArray *titles = [NSMutableArray array], *starts = [NSMutableArray array], *composers = [NSMutableArray array];
    BOOL composed = NO;
    NSMutableSet *artists = [NSMutableSet set], *years = [NSMutableSet set];
    NSMutableArray<NSString *> *labels = [NSMutableArray array];
    for (AlbumPart *q in al.parts) {
        [titles addObject:q->title];
        [composers addObject:composerNames(q->composer) ?: @""];
        composed |= [composers.lastObject length] > 0;
        [starts addObject:@(q->start)];
        if (q->albumArtist ?: q->artist) [artists addObject:q->albumArtist ?: q->artist];
        if (q->year) [years addObject:q->year];
        if (q->label) [labels addObject:q->label];
    }
    NSData *cover = nil;
    AVFormatContext *f = NULL;
    if (avformat_open_input(&f, p->path.fileSystemRepresentation, NULL, NULL) >= 0) {
        cover = [[FileTags alloc] initWithFormat:f path:p->path].coverArt;
        avformat_close_input(&f);
    }
    LibraryAlbum *r = [self albumWith:folder folder:folder date:newest title:p->album ?: folder.lastPathComponent
                    artist:artists.count > 1 ? @"Various Artists" : artists.anyObject
                      year:years.count == 1 ? years.anyObject : nil label:joinLabels(labels)
                    tracks:titles starts:starts composers:composed ? composers : @[] composer:nil duration:al.duration part:p cover:cover signature:signature];
    if (al.stretches.count == 1) return r;
    // Among versions the averages count: better than one that is all in the lowest format, worse than one all in the highest.
    double channels = 0, rate = 0, bits = 0;
    NSMutableArray<AlbumPart *> *firsts = [NSMutableArray array];
    for (Album *s in al.stretches) {
        AlbumPart *q = s.parts[0];
        const double share = s.duration / al.duration;
        [firsts addObject:q];
        channels += share * q->layout.nb_channels; rate += share * (q->dsf.bitRate ?: q->rate); bits += share * q->bits;
    }
    NSMutableDictionary *d = [r.dictionary mutableCopy];
    d[@"format"] = mixedFormat(firsts, NO); d[@"details"] = mixedFormat(firsts, YES);
    d[@"channels"] = @((NSInteger)(channels + 1e-6)); d[@"rate"] = @((NSInteger)(rate + 1e-6)); d[@"bits"] = @((NSInteger)(bits + 1e-6));
    return [[LibraryAlbum alloc] initWithDictionary:d];
}

- (nullable LibraryAlbum *)albumWith:(NSString *)path folder:(NSString *)folder date:(NSDate *)newest title:(NSString *)title artist:(nullable NSString *)artist
                                year:(nullable NSString *)year label:(nullable NSString *)label tracks:(NSArray *)tracks starts:(NSArray<NSNumber *> *)starts
                           composers:(NSArray<NSString *> *)composers composer:(nullable NSString *)composer duration:(double)secs part:(AlbumPart *)p cover:(nullable NSData *)cover signature:(NSString *)signature {
    NSMutableDictionary *d = [@{ @"path": path, @"folder": folder, @"title": title, @"tracks": tracks, @"starts": starts, @"composers": composers, @"duration": @(secs), @"date": newest, @"signature": signature,
                                 @"format": formatOf(p), @"details": detailsOf(p), @"channels": @(p->layout.nb_channels), @"rate": @(p->dsf.bitRate ?: p->rate), @"bits": @(p->bits), @"namedCover": @YES, @"allTagNames": @YES } mutableCopy];
    NSCharacterSet *space = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    d[@"title"] = [title stringByTrimmingCharactersInSet:space];
    d[@"artist"] = [artist stringByTrimmingCharactersInSet:space];
    d[@"composer"] = composer;
    d[@"label"] = label ? joinLabels(@[label]) : @"";
    d[@"year"] = year ?: folderYear(folder);
    d[@"thumb"] = cover ? [self saveThumb:cover name:[signature stringByAppendingString:@"-n"]] : nil;   // not the name used before namedCover
    return [[LibraryAlbum alloc] initWithDictionary:d];
}

// The name changes with the album's files, so a new cover never shows the old picture.
- (nullable NSString *)saveThumb:(NSData *)data name:(NSString *)name {
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!src) return nil;
    NSDictionary *o = @{ (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES, (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                         (id)kCGImageSourceThumbnailMaxPixelSize: @(kThumbPixels) };
    CGImageRef im = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)o);
    CFRelease(src);
    if (!im) return nil;
    NSString *p = [self saveImage:im name:name pixels:0];
    CGImageRelease(im);
    return p;
}
// pixels: the most in width and height, 0: as it is.
- (nullable NSString *)saveImage:(CGImageRef)im name:(NSString *)name pixels:(int)pixels {
    NSMutableData *out = [NSMutableData data];
    CGImageDestinationRef dst = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)out, CFSTR("public.jpeg"), 1, NULL);
    BOOL ok = NO;
    if (dst) {
        CGImageDestinationAddImage(dst, im, (__bridge CFDictionaryRef)(pixels ? @{ (id)kCGImageDestinationLossyCompressionQuality: @0.85, (id)kCGImageDestinationImageMaxPixelSize: @(pixels) }
                                                                              : @{ (id)kCGImageDestinationLossyCompressionQuality: @0.85 }));
        ok = CGImageDestinationFinalize(dst);
        CFRelease(dst);
    }
    NSString *p = [thumbDir stringByAppendingPathComponent:[name stringByAppendingPathExtension:@"jpg"]];
    [NSFileManager.defaultManager createDirectoryAtPath:thumbDir withIntermediateDirectories:YES attributes:nil error:nil];
    return ok && [out writeToFile:p atomically:YES] ? p : nil;
}
@end

// ---------------------------------------------------------------------------
@implementation Library {
    NSString *_dir;
    dispatch_queue_t _queue;
    NSArray<LibraryAlbum *> *_entries;   // as read: each disc of a set by itself
    NSSet<NSString *> *_offline;     // roots
    LibraryScan *_scan;              // the one under way
    CFAbsoluteTime _saved;           // when the index was last written
    NSMutableDictionary<NSString *, LibraryAlbum *> *_found;   // by path; not shown yet
    BOOL _again;                     // asked to scan while scanning
    NameIndex *_artists, *_composers;   // of _albums, made when first needed
    NSArray<NSArray<LibraryAlbum *> *> *_covers;   // what is shown as one album: its versions, the primary one first; likewise
    NSDictionary<NSString *, NSArray<LibraryAlbum *> *> *_versions;   // by path, for albums with several: these, then those taken out
    NSMutableSet<NSString *> *_primary, *_takenOut;   // the user's choices, by path
}

- (instancetype)initWithDirectory:(NSString *)dir kind:(LibraryKind)kind {
    if (!(self = [super init])) return nil;
    _kind = kind;
    _dir = dir;
    _queue = dispatch_queue_create("playatmos.library", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    _roots = @[]; _albums = @[]; _entries = @[]; _problems = @[]; _offline = [NSSet set];
    NSDictionary *v = [NSDictionary dictionaryWithContentsOfFile:[self choicesPath]];
    NSMutableSet *(^chosen)(NSString *) = ^(NSString *k) { return [NSMutableSet setWithArray:[v[k] isKindOfClass:NSArray.class] ? v[k] : @[]]; };
    _primary = chosen(@"primary"); _takenOut = chosen(@"takenOut");
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:[self indexPath]];
    if ([d[@"roots"] isKindOfClass:NSArray.class]) _roots = d[@"roots"];
    if ([d[@"version"] intValue] == kIndexVersion && [d[@"albums"] isKindOfClass:NSArray.class]) {
        NSMutableArray *a = [NSMutableArray array];
        for (NSDictionary *e in d[@"albums"]) {
            LibraryAlbum *al = [e isKindOfClass:NSDictionary.class] ? [[LibraryAlbum alloc] initWithDictionary:e] : nil;
            if (al) [a addObject:al];
        }
        [self setEntries:a];
    }
    return self;
}
- (void)setEntries:(NSArray<LibraryAlbum *> *)e { _entries = e; _artists = nil; _composers = nil; _covers = nil; _versions = nil; _albums = sorted(_kind == LibraryMovies ? e : joinDiscs(e), LibraryByArtist, NO); }
- (NSString *)indexPath { return [_dir stringByAppendingPathComponent:@"index.plist"]; }
- (NSString *)choicesPath { return [_dir stringByAppendingPathComponent:@"versions.plist"]; }   // not in the index, which can be made anew
- (NSString *)thumbDir { return [_dir stringByAppendingPathComponent:@"covers"]; }

- (void)save {
    _saved = CFAbsoluteTimeGetCurrent();
    NSMutableArray *a = [NSMutableArray array];
    for (LibraryAlbum *al in _entries) [a addObject:al.dictionary];
    [NSFileManager.defaultManager createDirectoryAtPath:_dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSData *d = [NSPropertyListSerialization dataWithPropertyList:@{ @"version": @(kIndexVersion), @"roots": _roots, @"albums": a }
                                                           format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
    if (![d writeToFile:[self indexPath] atomically:YES]) NSLog(@"PlayAtmos: the library index could not be saved in %@", _dir);
}
- (void)changed { if (self.onChange) self.onChange(); }

- (BOOL)addRoot:(NSString *)path {
    if (path.length > 1 && [path hasSuffix:@"/"]) path = [path substringToIndex:path.length - 1];
    NSMutableArray *r = [NSMutableArray array];
    for (NSString *o in _roots) {
        if (isWithin(path, o)) return NO;
        if (!isWithin(o, path)) [r addObject:o];   // else the new one covers it
    }
    [r addObject:path];
    _roots = r;
    [self save];
    [self scan];
    return YES;
}
- (void)removeRoot:(NSString *)path {
    NSMutableArray *r = [_roots mutableCopy];
    [r removeObject:path];
    _roots = r;
    [self setEntries:[self inRoots:_entries]];
    [self save];
    if (_scan) atomic_store(&_scan->stop, true);
    [self scan];   // tidies up the covers
    [self changed];
}
- (NSArray<LibraryAlbum *> *)inRoots:(NSArray<LibraryAlbum *> *)albums {
    NSMutableArray *r = [NSMutableArray array];
    for (LibraryAlbum *a in albums) if ([self rootOf:a]) [r addObject:a];
    return r;
}
- (nullable NSString *)rootOf:(LibraryAlbum *)a {
    for (NSString *r in _roots) if (isWithin(a.folder, r)) return r;
    return nil;
}
- (BOOL)isRootOffline:(NSString *)root { return [_offline containsObject:root]; }
- (BOOL)isOffline:(LibraryAlbum *)a { NSString *r = [self rootOf:a]; return r && [_offline containsObject:r]; }

- (void)scan {
    if (_scan) { _again = YES; return; }
    _again = NO;
    LibraryScan *s = [LibraryScan new];
    s->kind = _kind; s->roots = _roots; s->known = _entries; s->thumbDir = [self thumbDir];
    if ([self findsPosters]) s->posters = [[Posters alloc] initWithTokenFile:_tokenFile];
    __weak Library *ws = self;
    s->onFound = ^(LibraryAlbum *a) { dispatch_async(dispatch_get_main_queue(), ^{ [ws found:a]; }); };
    _scan = s;
    _saved = CFAbsoluteTimeGetCurrent();
    dispatch_async(_queue, ^{
        [s run];
        dispatch_async(dispatch_get_main_queue(), ^{ [ws finished:s]; });
    });
    [self changed];
}
- (BOOL)findsPosters { return _kind == LibraryMovies && _tokenFile && access(_tokenFile.fileSystemRepresentation, R_OK) == 0; }
- (BOOL)scanning { return _scan != nil; }

// Shown while the scan goes on, since the first one of a share takes a while; but some at a time,
// since each time everything is sorted and drawn again.
- (void)found:(LibraryAlbum *)a {
    if (!_found) {
        _found = [NSMutableDictionary dictionary];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self showFound]; });
    }
    _found[a.path] = a;
}
- (void)showFound {
    NSMutableDictionary<NSString *, LibraryAlbum *> *new = _found;
    _found = nil;
    if (!_scan || !new.count) return;   // finished: has shown everything
    NSMutableArray *all = [[self inRoots:new.allValues] mutableCopy];   // its folder may have been removed meanwhile
    for (LibraryAlbum *o in _entries) if (!new[o.path]) [all addObject:o];
    [self setEntries:all];
    if (CFAbsoluteTimeGetCurrent() - _saved > kSaveEvery) [self save];
    [self changed];
}
- (void)finished:(LibraryScan *)s {
    if (atomic_load(&s->stop) && _found) [self showFound];
    [_found removeAllObjects];
    _scan = nil;
    if (!atomic_load(&s->stop)) {   // a stopped scan hasn't seen everything
        [self setEntries:[self inRoots:s->result.allValues]];
        _offline = [NSSet setWithArray:s->offline];
        _problems = s->problems;
        [self save];
        [self removeOldThumbs];
    }
    if (_again) [self scan]; else [self changed];
}
- (void)removeOldThumbs {
    NSMutableSet *used = [NSMutableSet set];
    for (LibraryAlbum *a in _entries) {
        if (a.thumb) [used addObject:a.thumb.lastPathComponent];
        if (a.poster) [used addObject:a.poster.lastPathComponent];
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *n in [fm contentsOfDirectoryAtPath:[self thumbDir] error:nil])
        if ([n.pathExtension isEqualToString:@"jpg"] && ![used containsObject:n]) [fm removeItemAtPath:[[self thumbDir] stringByAppendingPathComponent:n] error:nil];
}

- (NameIndex *)artists {
    if (_artists) return _artists;
    NSMutableArray<NSString *> *tags = [NSMutableArray array];
    for (LibraryAlbum *a in _albums) [tags addObject:a.artist ?: @""];
    return _artists = [[NameIndex alloc] initWithTags:tags];
}
- (NSArray<LibraryFilter *> *)artistsOf:(LibraryAlbum *)a {
    NSMutableArray *r = [NSMutableArray array];
    for (NameLink *n in [[self artists] linksIn:a.artist]) [r addObject:[[LibraryFilter alloc] initWithKind:LibraryFilterArtist name:n.name range:n.range keys:n.keys]];
    return r;
}
- (LibraryFilter *)yearOf:(LibraryAlbum *)a {
    return a.year ? [[LibraryFilter alloc] initWithKind:LibraryFilterYear name:(NSString *_Nonnull)a.year range:NSMakeRange(0, a.year.length) keys:[NSSet set]] : nil;
}
- (NSArray<LibraryFilter *> *)labelsOf:(LibraryAlbum *)a {
    NSMutableArray *r = [NSMutableArray array];
    NSString *label = a.label ?: @"";
    for (NSValue *v in labelNames(label)) {
        NSString *name = [label substringWithRange:v.rangeValue];
        [r addObject:[[LibraryFilter alloc] initWithKind:LibraryFilterLabel name:name range:v.rangeValue keys:[NSSet setWithObject:plain(name)]]];
    }
    return r;
}
// Each once. Those known only for the whole album count as well.
static NSSet<NSString *> *composerTags(LibraryAlbum *a) {
    NSMutableSet<NSString *> *r = [NSMutableSet setWithArray:a.composers];
    if (a.composer) [r addObject:(NSString *_Nonnull)a.composer];
    [r removeObject:@""];
    return r;
}
- (NameIndex *)composers {
    if (_composers) return _composers;
    NSMutableSet<NSString *> *tags = [NSMutableSet set];
    for (LibraryAlbum *a in _albums) [tags unionSet:composerTags(a)];
    return _composers = [[NameIndex alloc] initWithTags:tags.allObjects];
}
- (NSArray<LibraryFilter *> *)composersIn:(NSString *)tag {
    NSSet<NSString *> *nobody = [NSSet setWithObjects:@"traditional", @"trad", @"anonymous", @"anon", @"unknown", nil];
    NSMutableArray *r = [NSMutableArray array];
    for (NameLink *n in [[self composers] linksIn:tag])
        if (![n.keys isSubsetOfSet:nobody]) [r addObject:[[LibraryFilter alloc] initWithKind:LibraryFilterComposer name:n.name range:n.range keys:n.keys]];
    return r;
}
- (NSIndexSet *)tracksOf:(LibraryAlbum *)a by:(LibraryFilter *)f {
    NSMutableIndexSet *r = [NSMutableIndexSet indexSet];
    if (f.kind != LibraryFilterComposer || !f) return r;
    NSSet<NSString *> *keys = [[self composers] keysOf:f.name before:f.keys];
    for (NSUInteger i = 0; i < a.composers.count; i++) if ([[self composers] tag:a.composers[i] hasAll:keys]) [r addIndex:i];
    return r.count < a.composers.count ? r : [NSIndexSet indexSet];
}
- (BOOL)filter:(nullable LibraryFilter *)f takes:(LibraryAlbum *)a {
    if (!f) return YES;
    switch (f.kind) {
        case LibraryFilterArtist: return [[self artists] tag:a.artist hasAll:[[self artists] keysOf:f.name before:f.keys]];
        case LibraryFilterYear: return [a.year isEqualToString:f.name];
        case LibraryFilterLabel:
            for (LibraryFilter *l in [self labelsOf:a]) if ([l.keys isEqualToSet:f.keys]) return YES;
            return NO;
        case LibraryFilterComposer: {
            NSSet<NSString *> *keys = [[self composers] keysOf:f.name before:f.keys];
            for (NSString *t in composerTags(a)) if ([[self composers] tag:t hasAll:keys]) return YES;
            return NO;
        }
    }
}
- (NSArray<LibraryAlbum *> *)albumsMatching:(NSString *)text within:(LibraryFilter *)filter order:(LibraryOrder)order descending:(BOOL)descending {
    NSMutableArray *r = [NSMutableArray array];
    NSArray *words = searchWords(text);
    [self findVersions];
    for (NSArray<LibraryAlbum *> *versions in _covers)
    {
        LibraryAlbum *first = nil;   // rather one that can be played now
        for (LibraryAlbum *a in versions) if ([self filter:filter takes:a] && [a matches:words] && (!first || ![self isOffline:a])) {
            first = a;
            if (versions.count == 1 || ![self isOffline:a]) break;
        }
        if (first) [r addObject:first];
    }
    return sorted(r, order, descending);
}

// --- Versions ---
// The better one first, if the user has not chosen.
- (NSArray<LibraryAlbum *> *)inOrder:(NSArray<LibraryAlbum *> *)versions {
    return [versions sortedArrayUsingComparator:^NSComparisonResult(LibraryAlbum *x, LibraryAlbum *y) {
        NSInteger d = [self isTakenOut:x] - [self isTakenOut:y];
        if (!d) d = [self->_primary containsObject:y.path] - [self->_primary containsObject:x.path];
        if (!d) d = y.channels - x.channels;
        if (!d) d = y.rate - x.rate;
        if (!d) d = y.bits - x.bits;
        if (d) return d < 0 ? NSOrderedAscending : NSOrderedDescending;
        NSComparisonResult r = [y.date compare:x.date];   // no more than a hint: the newer files
        return r ?: [x.path compare:y.path];
    }];
}
- (void)findVersions {
    if (_covers) return;
    NSMutableArray<NSArray<LibraryAlbum *> *> *covers = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSArray<LibraryAlbum *> *> *all = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSMutableArray<LibraryAlbum *> *> *titles = [NSMutableDictionary dictionary];
    for (LibraryAlbum *a in _albums) {
        NSString *t = plain(a.title);
        if (!t.length) t = a.title;   // "÷"
        if (_kind == LibraryMovies) { [covers addObject:@[a]]; continue; }
        if (!titles[t]) titles[t] = [NSMutableArray array];
        [titles[t] addObject:a];
    }
    for (NSArray<LibraryAlbum *> *same in titles.allValues) {
        if (same.count == 1) { [covers addObject:same]; continue; }
        NSMutableDictionary<NSString *, NSSet<NSString *> *> *names = [NSMutableDictionary dictionary];
        for (LibraryAlbum *a in same) {
            NSMutableSet *n = [NSMutableSet set];
            for (NameLink *l in [[self artists] linksIn:a.artist]) [n unionSet:l.keys];
            names[a.path] = n;
        }
        BOOL (^match)(LibraryAlbum *, LibraryAlbum *) = ^BOOL(LibraryAlbum *x, LibraryAlbum *y) {
            NSSet *n = names[x.path], *m = names[y.path];
            return MAX(x.tracks.count, 1u) == MAX(y.tracks.count, 1u) && fabs(x.duration - y.duration) <= kVersionSeconds
                && (n.count || m.count ? [n intersectsSet:m] : x.artist.length && y.artist.length);   // no names in a tag: "Various Artists"
        };
        NSMutableArray<NSMutableArray<LibraryAlbum *> *> *groups = [NSMutableArray array];
        for (LibraryAlbum *a in same) {
            NSMutableArray<LibraryAlbum *> *mine = [NSMutableArray arrayWithObject:a];
            for (NSMutableArray<LibraryAlbum *> *g in [groups copy]) for (LibraryAlbum *b in g) if (match(a, b)) {   // joins groups that both match
                [mine addObjectsFromArray:g];
                [groups removeObjectIdenticalTo:g];
                break;
            }
            [groups addObject:mine];
        }
        for (NSArray<LibraryAlbum *> *g in groups) {
            NSArray<LibraryAlbum *> *versions = [self inOrder:g];
            NSMutableArray *together = [NSMutableArray array];
            for (LibraryAlbum *a in versions) {
                if (g.count > 1) all[a.path] = versions;
                if (g.count > 1 && [self isTakenOut:a]) [covers addObject:@[a]]; else [together addObject:a];
            }
            if (together.count) [covers addObject:together];
        }
    }
    _covers = covers; _versions = all;
}
- (BOOL)isTakenOut:(LibraryAlbum *)a { return [_takenOut containsObject:a.path]; }
- (NSArray<LibraryAlbum *> *)allVersionsOf:(LibraryAlbum *)a { [self findVersions]; return _versions[a.path] ?: @[a]; }
- (NSArray<LibraryAlbum *> *)versionsOf:(LibraryAlbum *)a {
    if ([self isTakenOut:a]) return @[a];
    NSMutableArray *r = [NSMutableArray array];
    for (LibraryAlbum *v in [self allVersionsOf:a]) if (![self isTakenOut:v]) [r addObject:v];
    return r;
}
- (void)makePrimary:(LibraryAlbum *)a {
    for (LibraryAlbum *v in [self versionsOf:a]) [_primary removeObject:v.path];
    [_primary addObject:a.path];
    [self choicesChanged];
}
- (void)takeOut:(LibraryAlbum *)a {
    [_primary removeObject:a.path];
    [_takenOut addObject:a.path];
    [self choicesChanged];
}
- (void)putBack:(LibraryAlbum *)a {
    [_takenOut removeObject:a.path];
    [self choicesChanged];
}
- (void)choicesChanged {
    _covers = nil; _versions = nil;
    [NSFileManager.defaultManager createDirectoryAtPath:_dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSDictionary *d = @{ @"primary": [_primary.allObjects sortedArrayUsingSelector:@selector(compare:)], @"takenOut": [_takenOut.allObjects sortedArrayUsingSelector:@selector(compare:)] };
    if (![d writeToFile:[self choicesPath] atomically:YES]) NSLog(@"PlayAtmos: the choice of versions could not be saved in %@", _dir);
    [self changed];
}
@end
