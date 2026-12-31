// A folder of tracks played as one gapless album: finds the tracks, puts them in order on
// one timeline (in samples), and reads any part of it across track boundaries.  Where the format
// changes from one track to the next, a new stretch begins, with a timeline of its own.

#import <Foundation/Foundation.h>
#import "AudioDecoder.h"
#import "DSD.h"

NS_ASSUME_NONNULL_BEGIN

// One file of an album: where it lies on the album's timeline.
@interface AlbumPart : NSObject {
@public
    NSString *path, *title, *artist, *album, *albumArtist, *year, *label, *composer;
    int disc, track;
    enum AVCodecID codec;
    int rate, bits;           // bits: 0 if the header doesn't say
    AVChannelLayout layout;   // of what plays (heightLayout), else the file's own
    BOOL heights;             // plays as 7.1.4
    int64_t first, count;     // samples, in its stretch
    double start;             // seconds, in the whole album
    DSFInfo dsf;              // of a .dsf file, else dsf.bitRate is 0; rate and count are then those of the PCM made of it
}
@end

/// The kinds of files that make an album, by extension, the preferred ones first.
NSArray<NSString *> *albumFileTypes(void);

/// What the file's header says; nil if it can't be read.
AlbumPart *_Nullable probePart(NSString *path);

@interface Album : NSObject
/// Finds the folder's tracks.  Returns nil with `*single` set if it has only one (to be played
/// as a plain file), or nil with `*message` set if it can't be played.
+ (nullable instancetype)albumInFolder:(NSString *)folder single:(NSString *_Nullable *_Nonnull)single
                               message:(NSString *_Nullable *_Nonnull)message;
/// No tracks in the folder itself, but other folders.  NO if it can't be read or isn't a folder.
+ (BOOL)onlyFoldersIn:(NSString *)folder;
@property (readonly) NSString *folder;
@property (readonly) NSArray<AlbumPart *> *parts;   // in playing order
@property (readonly) double duration;               // seconds
/// Neighboring tracks of one format, as albums of their own; only itself if all have the same.
@property (readonly) NSArray<Album *> *stretches;
// The rest is for a stretch.
@property (readonly) int64_t samples;
@property (readonly) int rate;
/// Samples [n0, n1) of the stretch, in the output format of `like`.  Always the full count: whatever
/// a part fails to deliver is silent, so the tracks after it stay in place; `*missing` is then YES.
- (int32_t *_Nullable *_Nullable)pcmFrom:(int64_t)n0 to:(int64_t)n1 like:(AudioDecoder *)like missing:(BOOL *)missing;
@end

NS_ASSUME_NONNULL_END
