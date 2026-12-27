#import <Cocoa/Cocoa.h>
#import <ImageIO/ImageIO.h>
#import <CommonCrypto/CommonDigest.h>
#include <dirent.h>
#include <stdatomic.h>
#include <sys/stat.h>
#import "Library.h"
#import "Album.h"
#import "FileInfo.h"
#import "Films.h"
#import "Posters.h"
#import "Tracks.h"

static const int kIndexVersion = 2;      // other versions: the albums are read again
static const int kThumbPixels = 400, kStillPixels = 640;
static const double kAskAgain = 30 * 86400;   // seconds until a film without a poster is looked up again
static const double kSaveEvery = 15;     // seconds, while a scan finds new things: a long one may be interrupted

@interface LibraryAlbum ()
@property (readonly) NSString *path;        // the first of paths
@property (readonly) NSString *signature;   // of the files it was read from; changes when they do
- (BOOL)matches:(NSArray<NSString *> *)words;   // from searchWords
@property (readwrite) NSArray<LibraryAlbum *> *discs;
@property (readonly) BOOL readComposers;    // NO in an index from before they were kept
@property (readonly, nullable) NSDate *asked;   // when a poster was looked for
@end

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
    for (NSString *s in @[_artist ?: @"", _year ?: @"", _format ?: @"", common ?: @"", _composer ?: @""]) [head addObject:plain(s)];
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
- (NSIndexSet *)allTracksMatching:(NSString *)text {
    NSMutableIndexSet *r = [[self tracksMatching:text] mutableCopy];
    NSArray<NSString *> *words = searchWords(text);
    for (NSUInteger i = 0; words.count && i < _plainTracks.count; i++) {
        BOOL all = YES;
        for (NSString *w in words) all &= has(_plainTracks[i], w);
        if (all) [r addIndex:i];
    }
    return r;
}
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
- (nullable instancetype)initWithDictionary:(NSDictionary *)d {
    if (!(self = [super init])) return nil;
    NSString *(^str)(NSString *) = ^NSString *(NSString *k) { return [d[k] isKindOfClass:NSString.class] ? d[k] : nil; };
    _path = str(@"path"); _folder = str(@"folder"); _title = str(@"title"); _signature = str(@"signature");
    if (!_path || !_folder || !_title || !_signature) return nil;
    _paths = [d[@"paths"] isKindOfClass:NSArray.class] ? d[@"paths"] : @[_path];
    _format = str(@"format");
    _artist = str(@"artist"); _year = str(@"year"); _thumb = str(@"thumb"); _poster = str(@"poster");
    _asked = [d[@"asked"] isKindOfClass:NSDate.class] ? d[@"asked"] : nil;
    _tracks = [d[@"tracks"] isKindOfClass:NSArray.class] ? d[@"tracks"] : @[];
    _starts = [d[@"starts"] isKindOfClass:NSArray.class] ? d[@"starts"] : @[];
    _readComposers = [d[@"composers"] isKindOfClass:NSArray.class];
    _composers = _readComposers ? d[@"composers"] : @[];
    _composer = str(@"composer");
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
    for (NSArray<LibraryAlbum *> *set in sets.allValues) {
        if (set.count == 1) { [r addObject:set[0]]; continue; }
        NSArray<LibraryAlbum *> *discs = [set sortedArrayUsingComparator:^NSComparisonResult(LibraryAlbum *x, LibraryAlbum *y) { return [x.path localizedStandardCompare:y.path]; }];
        NSMutableDictionary *d = [discs[0].dictionary mutableCopy];
        NSMutableArray *tracks = [NSMutableArray array], *composers = [NSMutableArray array];
        NSMutableOrderedSet *names = [NSMutableOrderedSet orderedSet];
        NSMutableSet *artists = [NSMutableSet set], *years = [NSMutableSet set];
        double secs = 0; NSDate *newest = NSDate.distantPast;
        for (LibraryAlbum *a in discs) {
            [tracks addObjectsFromArray:a.tracks];
            for (NSUInteger i = 0; i < a.tracks.count; i++) [composers addObject:a.composers.count == a.tracks.count ? a.composers[i] : @""];
            if (a.composer) [names addObject:a.composer];
            if (a.artist) [artists addObject:a.artist];
            if (a.year) [years addObject:a.year];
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
    NSMutableArray<NSString *> *problems;
}
- (void)run;
@end

@implementation LibraryScan {
    NSMutableDictionary<NSString *, NSMutableArray<LibraryAlbum *> *> *_knownIn;   // by folder
    NSMutableArray<dispatch_block_t> *_jobs; // films to read, after the folders have been listed
    NSDate *_newest;                         // audio file in the folder being read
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
    if (posters && !atomic_load(&stop)) {
        for (LibraryAlbum *a in result.allValues) if ([self wantsPoster:a]) {
            dispatch_block_t job = ^{ [self findPoster:a]; };
            [_jobs addObject:job];
        }
        [self runJobs];
        if (posters.trouble) [problems addObject:posters.trouble];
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

// NO if the folder can't be listed. Files are only looked at (stat) in folders with .wv or .wav files:
// one request per file adds up on a share. Symbolic links aren't followed, they may lead in circles.
- (BOOL)walk:(NSString *)folder isRoot:(BOOL)isRoot {
    if (atomic_load(&stop)) return YES;
    DIR *d = opendir(folder.fileSystemRepresentation);
    if (!d) return NO;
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
        else if (type == DT_REG) { [files addObject:n]; if (kind == LibraryMovies ? isFilmFile(n) : [@[@"wv", @"wav"] containsObject:n.pathExtension.lowercaseString]) media = YES; }
    }
    BOOL failed = errno != 0;
    closedir(d);
    if (failed) return NO;
    // An empty mount point looks like an empty folder; don't forget everything because of it.
    if (isRoot && !subs.count && !files.count) return NO;
    if (media && kind == LibraryMovies) [self readFilmsIn:folder files:files];
    else if (media) [self readAlbumsIn:folder files:files];
    for (NSString *n in subs) {
        @autoreleasepool {
            NSString *p = [folder stringByAppendingPathComponent:n];
            if (![self walk:p isRoot:NO]) [self keepBelow:p];
        }
    }
    return YES;
}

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
        if (f.incomplete || (poster && !image)) d[@"signature"] = [signature stringByAppendingString:@"-again"];   // matches nothing: the next scan reads it again
        a = [[LibraryAlbum alloc] initWithDictionary:d];
    }
    @synchronized (self) {
        if (a) result[path] = a;
        else {
            [problems addObject:[path.lastPathComponent stringByAppendingString:@": could not be read, or has no video"]];
            if (old) result[path] = old;
        }
    }
    if (a) onFound(a);
}

- (void)readAlbumsIn:(NSString *)folder files:(NSArray<NSString *> *)files {
    NSMutableString *sig = [NSMutableString string], *text = [NSMutableString string];
    _newest = NSDate.distantPast;
    NSMutableSet<NSString *> *cues = [NSMutableSet set];
    NSMutableArray<NSString *> *wvs = [NSMutableArray array], *wavs = [NSMutableArray array];
    NSSet *matter = [NSSet setWithArray:@[@"wv", @"wav", @"cue", @"jpg", @"jpeg", @"png"]];
    for (NSString *n in [files sortedArrayUsingSelector:@selector(compare:)]) {
        NSString *ext = n.pathExtension.lowercaseString;
        struct stat s;
        if ([n isEqualToString:@"album.txt"]) [text appendString:fileSignature([folder stringByAppendingPathComponent:n], &s)];
        if (![matter containsObject:ext]) continue;
        [sig appendString:fileSignature([folder stringByAppendingPathComponent:n], &s)];
        if ([@[@"wv", @"wav"] containsObject:ext]) {
            [[ext isEqualToString:@"wv"] ? wvs : wavs addObject:n];
            _newest = [_newest laterDate:[NSDate dateWithTimeIntervalSince1970:s.st_mtimespec.tv_sec]];
        }
        if ([ext isEqualToString:@"cue"]) [cues addObject:n.stringByDeletingPathExtension];
    }
    // Files with a cue sheet are albums of their own; otherwise the files are the tracks of one.
    // WAVs next to WavPack files are taken to be the same music.
    if (!wvs.count) wvs = wavs;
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
        if ([old.signature isEqualToString:signature] && thumbThere && old.starts.count == old.tracks.count && old.readComposers) { result[p] = old; continue; }
        @autoreleasepool {
            NSString *problem = nil;
            LibraryAlbum *a = own ? [self readFile:p folder:folder signature:signature problem:&problem]
                                  : [self readFolder:p first:[p stringByAppendingPathComponent:wvs[0]] signature:signature problem:&problem];
            if (a) { result[p] = a; onFound(a); }
            else if (problem) {
                [problems addObject:[NSString stringWithFormat:@"%@: %@", p.lastPathComponent, problem]];
                if (old) result[p] = old;   // perhaps a copy still under way
            }
        }
    }
}

static NSString *formatOf(AlbumPart *p) {
    return [NSString stringWithFormat:@"%@ · %.4g kHz", p->layout.nb_channels == 10 ? @"5.1.4" : @"7.1.4", p->rate / 1000.0];
}

// Both return nil without a problem for files without height channels.
- (nullable LibraryAlbum *)readFile:(NSString *)path folder:(NSString *)folder signature:(NSString *)signature problem:(NSString **)problem {
    AlbumPart *p = probePart(path);
    if (p && !p->heights) return nil;
    AVFormatContext *f = NULL;
    if (!p || avformat_open_input(&f, path.fileSystemRepresentation, NULL, NULL) < 0) { *problem = @"could not be read"; return nil; }
    LibraryAlbum *r = nil;
    {
        FileTags *t = [[FileTags alloc] initWithFormat:f path:path];
        CueSheet *c = [CueSheet sheetBesideAudio:path];
        double secs = p->count / (double)p->rate;
        NSString *tag = c.composer ?: t.composer;
        NSArray<NSString *> *composers = trackComposers(c.tracks ?: @[], tag);
        r = [self albumWith:path folder:folder title:c.title ?: t.album ?: t.title ?: path.lastPathComponent.stringByDeletingPathExtension
                     artist:c.performer ?: t.artist year:c.year ?: t.year
                     tracks:[c.tracks valueForKey:@"title"] ?: @[] starts:[c.tracks valueForKey:@"start"] ?: @[] composers:composers composer:composers.count ? nil : composerNames(tag) duration:secs format:formatOf(p) cover:t.coverArt signature:signature];
    }
    avformat_close_input(&f);
    return r;
}

- (nullable LibraryAlbum *)readFolder:(NSString *)folder first:(NSString *)first signature:(NSString *)signature problem:(NSString **)problem {
    AlbumPart *one = probePart(first);
    if (one && !one->heights) return nil;   // don't read the rest
    NSString *single = nil, *message = nil;
    Album *al = [Album albumInFolder:folder single:&single message:&message];   // the check that opening it makes, too
    if (!al) { *problem = message ?: @"could not be read"; return nil; }
    AlbumPart *p = al.parts[0];
    if (!p->heights) return nil;
    NSMutableArray *titles = [NSMutableArray array], *starts = [NSMutableArray array], *composers = [NSMutableArray array];
    BOOL composed = NO;
    NSMutableSet *artists = [NSMutableSet set], *years = [NSMutableSet set];
    for (AlbumPart *q in al.parts) {
        [titles addObject:q->title];
        [composers addObject:composerNames(q->composer) ?: @""];
        composed |= [composers.lastObject length] > 0;
        [starts addObject:@(q->first / (double)al.rate)];
        if (q->albumArtist ?: q->artist) [artists addObject:q->albumArtist ?: q->artist];
        if (q->year) [years addObject:q->year];
    }
    NSData *cover = nil;
    AVFormatContext *f = NULL;
    if (avformat_open_input(&f, p->path.fileSystemRepresentation, NULL, NULL) >= 0) {
        cover = [[FileTags alloc] initWithFormat:f path:p->path].coverArt;
        avformat_close_input(&f);
    }
    return [self albumWith:folder folder:folder title:p->album ?: folder.lastPathComponent
                    artist:artists.count > 1 ? @"Various Artists" : artists.anyObject
                      year:years.count == 1 ? years.anyObject : nil
                    tracks:titles starts:starts composers:composed ? composers : @[] composer:nil duration:al.samples / (double)al.rate format:formatOf(p) cover:cover signature:signature];
}

- (nullable LibraryAlbum *)albumWith:(NSString *)path folder:(NSString *)folder title:(NSString *)title artist:(nullable NSString *)artist
                                year:(nullable NSString *)year tracks:(NSArray *)tracks starts:(NSArray<NSNumber *> *)starts
                           composers:(NSArray<NSString *> *)composers composer:(nullable NSString *)composer duration:(double)secs format:(NSString *)format cover:(nullable NSData *)cover signature:(NSString *)signature {
    NSMutableDictionary *d = [@{ @"path": path, @"folder": folder, @"title": title, @"tracks": tracks, @"starts": starts, @"composers": composers, @"duration": @(secs), @"date": _newest, @"format": format, @"signature": signature } mutableCopy];
    NSCharacterSet *space = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    d[@"title"] = [title stringByTrimmingCharactersInSet:space];
    d[@"artist"] = [artist stringByTrimmingCharactersInSet:space];
    d[@"composer"] = composer;
    d[@"year"] = year ?: folderYear(folder);
    d[@"thumb"] = cover ? [self saveThumb:cover name:signature] : nil;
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
    BOOL _again;                     // asked to scan while scanning
}

- (instancetype)initWithDirectory:(NSString *)dir kind:(LibraryKind)kind {
    if (!(self = [super init])) return nil;
    _kind = kind;
    _dir = dir;
    _queue = dispatch_queue_create("playatmos.library", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    _roots = @[]; _albums = @[]; _entries = @[]; _problems = @[]; _offline = [NSSet set];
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
- (void)setEntries:(NSArray<LibraryAlbum *> *)e { _entries = e; _albums = sorted(_kind == LibraryMovies ? e : joinDiscs(e), LibraryByArtist, NO); }
- (NSString *)indexPath { return [_dir stringByAppendingPathComponent:@"index.plist"]; }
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

// Shown at once: the first scan of a share takes a while.
- (void)found:(LibraryAlbum *)a {
    if (![self rootOf:a]) return;   // its folder was removed meanwhile
    NSMutableArray *all = [NSMutableArray arrayWithObject:a];
    for (LibraryAlbum *o in _entries) if (![o.path isEqualToString:a.path]) [all addObject:o];
    [self setEntries:all];
    if (CFAbsoluteTimeGetCurrent() - _saved > kSaveEvery) [self save];
    [self changed];
}
- (void)finished:(LibraryScan *)s {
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

- (NSArray<LibraryAlbum *> *)albumsMatching:(NSString *)text order:(LibraryOrder)order descending:(BOOL)descending {
    NSMutableArray *r = [NSMutableArray array];
    NSArray *words = searchWords(text);
    for (LibraryAlbum *a in _albums) if ([a matches:words]) [r addObject:a];
    return sorted(r, order, descending);
}
@end
