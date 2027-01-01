// The library: folders the user added, and an index of what is in them: albums
// (WavPack, FLAC, WAV, DSF or SACD images), or films.  Each kind has a library of its own.  Knows nothing about playing: an album is only paths that main.m opens like any others.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Accents can be stored in two ways: a path from a URL and one from a folder listing may differ in that.
BOOL samePath(NSString *_Nullable a, NSString *_Nullable b);

/// What the last scan could not take in.
@interface LibraryProblem : NSObject
@property (readonly, nullable) NSString *name, *path;   // nil if it is about no file or folder
@property (readonly) NSString *reason;
@property (readonly) NSString *text;             // both, on one line
@end

/// An album or a film.
@interface LibraryAlbum : NSObject
@property (readonly) NSArray<NSString *> *paths;  // what to open: a file or a folder of tracks; one for each disc
@property (readonly) NSString *folder;           // where it lies
@property (readonly) NSString *title;
@property (readonly, nullable) NSString *artist, *year;
@property (readonly, nullable) NSString *label;     // several with "; " between them
@property (readonly) NSArray<NSString *> *tracks;   // titles
@property (readonly) NSArray<NSNumber *> *starts;   // of the tracks, seconds; empty for a set of discs
@property (readonly) NSArray<NSString *> *composers;   // of the tracks, see trackComposers
@property (readonly, nullable) NSString *composer;     // names known only for the whole album
@property (readonly, nullable) NSString *composerOfAll;   // if it is the same for all tracks and discs; may be several names
@property (readonly) NSArray<LibraryAlbum *> *discs;   // of a set; else only itself
@property (readonly) double duration;            // seconds
@property (readonly, nullable) NSString *format;    // "7.1.4 · 48 kHz"; films: "4K · Atmos"
@property (readonly, nullable) NSString *details;   // "7.1.4 · WavPack · 48 kHz · 24-bit"; nil for films
@property (readonly) NSDate *date;               // of its newest audio file
@property (readonly, nullable) NSString *thumb;  // small copy of the cover, on this Mac
@property (readonly, nullable) NSString *poster; // likewise, a film's poster from TMDB
/// The tracks a search found the album by; none if its title, artist, year, label and format are enough.
- (NSIndexSet *)tracksMatching:(NSString *)text;
/// The first of them for the line under the cover: its title, or its composer if that is what fits. nil if none.
- (nullable NSString *)matchFor:(NSString *)text;
/// The same, and the tracks that have all the words themselves; none if that is every track, since marking them all would say nothing.
- (NSIndexSet *)allTracksMatching:(NSString *)text;
/// The first of them, also if every track has the words; NSNotFound if none has.
- (NSUInteger)firstTrackMatching:(NSString *)text;
@end

/// PDFs with "booklet" in their name in the album's folder or, for a set, in those of its discs (for a single disc also in the folder above). Reads the folders, which can take
/// long on a share: not for the main thread.
NSArray<NSString *> *bookletsOf(LibraryAlbum *album);

/// Small letters without accents, and one space before each word.
NSString *searchForm(NSString *text);

/// Shows only some albums. For folders, add a kind.
typedef NS_ENUM(NSInteger, LibraryFilterKind) { LibraryFilterArtist, LibraryFilterYear, LibraryFilterLabel, LibraryFilterComposer };
@interface LibraryFilter : NSObject
@property (readonly) LibraryFilterKind kind;
@property (readonly) NSString *name;
@property (readonly) NSRange range;      // of the name in the text it was found in
@property (readonly) NSString *albums;   // "albums by Ida Berg", "albums of 1984", "albums on BIS", "albums with music by Ida Berg"
- (LibraryFilter *)movedBy:(NSUInteger)n;   // for a text with n characters more before it
@end

typedef NS_ENUM(NSInteger, LibraryOrder) { LibraryByArtist, LibraryByTitle, LibraryByYear, LibraryByDate };

typedef NS_ENUM(NSInteger, LibraryKind) { LibraryMusic, LibraryMovies };

@interface Library : NSObject
/// `dir` holds the index and the covers' small copies; created when first needed.
- (instancetype)initWithDirectory:(NSString *)dir kind:(LibraryKind)kind;
@property (readonly) LibraryKind kind;
/// Where the TMDB token for film posters is; set before the first scan.
@property (copy, nullable) NSString *tokenFile;
@property (readonly) BOOL findsPosters;
@property (readonly) NSArray<NSString *> *roots;            // the folders added, in the order added
@property (readonly) NSArray<LibraryAlbum *> *albums;       // by artist, year, title; every version
@property (readonly) BOOL scanning;
/// Albums found but not listed because they couldn't be read, with the reason.
@property (readonly) NSArray<LibraryProblem *> *problems;
/// Called on the main thread after any change of the above.
@property (copy, nullable) void (^onChange)(void);

/// NO if the folder is in the library already, itself or within another one.
- (BOOL)addRoot:(NSString *)path;
- (void)removeRoot:(NSString *)path;
/// Look for new, changed and removed albums, in the background. Only those are read.
- (void)scan;
/// In a folder that couldn't be reached at the last scan (a share that isn't mounted).
- (BOOL)isOffline:(LibraryAlbum *)album;
- (BOOL)isRootOffline:(NSString *)root;
/// Every word of `text` begins a word of the title, artist, composer, year, format or a track title; accents, case and
/// punctuation don't matter. Of several versions of an album only the first that fits.
- (NSArray<LibraryAlbum *> *)albumsMatching:(NSString *)text within:(nullable LibraryFilter *)filter order:(LibraryOrder)order descending:(BOOL)descending;
/// One for each name in the album's artist; names with "," or "&" between them that never occur without each other share one.
- (NSArray<LibraryFilter *> *)artistsOf:(LibraryAlbum *)album;
- (nullable LibraryFilter *)yearOf:(LibraryAlbum *)album;
- (NSArray<LibraryFilter *> *)labelsOf:(LibraryAlbum *)album;
/// The names in a composer tag, of a track or a whole album, as for artists; none for "Traditional" or "Anonymous".
- (NSArray<LibraryFilter *> *)composersIn:(nullable NSString *)tag;
/// The tracks by the filter's composer; none if that is every track, or for other filters.
- (NSIndexSet *)tracksOf:(LibraryAlbum *)album by:(nullable LibraryFilter *)filter;

/// Versions of an album: the same title, a name in common in the artist, as many tracks and nearly the same length. The
/// first is the primary one, shown for all: the user's choice, else the one with the most channels, then the highest
/// sample rate and bit depth. Those the user took out are albums of their own.
/// Those shown as one album with this one, itself included.
- (NSArray<LibraryAlbum *> *)versionsOf:(LibraryAlbum *)album;
/// Also those taken out, at the end.
- (NSArray<LibraryAlbum *> *)allVersionsOf:(LibraryAlbum *)album;
- (BOOL)isTakenOut:(LibraryAlbum *)album;
/// Remembered beside the index, by path.
- (void)makePrimary:(LibraryAlbum *)album;
- (void)takeOut:(LibraryAlbum *)album;
- (void)putBack:(LibraryAlbum *)album;
@end

NS_ASSUME_NONNULL_END
