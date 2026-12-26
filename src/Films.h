// What the library shows of a film: title and year from its name, length, format, and a picture:
// a poster if there is one, else a still from the film.

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

BOOL isFilmFile(NSString *name);
/// Samples, trailers and extras beside a film, by name (and size: samples are small, and a large file with a year is a film).
BOOL isFilmExtra(NSString *name, long long bytes);
/// "Blue.Train.2000.BluRay.1080p.DTS-X.mkv" -> "Blue Train", 2000.  alone: the only film in its folder,
/// whose name is then used if the file's has no year.
NSString *filmTitle(NSString *path, BOOL alone, NSString *_Nullable *_Nonnull year);
/// The poster among the images in the film's folder, nil if none is evidently one.
NSString *_Nullable posterFor(NSString *film, NSArray<NSString *> *images);

@interface Film : NSObject
@property (readonly) double duration;
@property (readonly) NSString *format;            // "4K · Atmos", may be empty
/// Embedded cover, encoded.
@property (readonly, nullable) NSData *cover;
/// nil if the file can't be read, or has no video.  still: also look for a frame.
+ (nullable instancetype)filmWithPath:(NSString *)path still:(BOOL)still;
/// Reading took too long or failed on the way, so a picture may be missing: try again another time.
@property (readonly) BOOL incomplete;
/// 16:9, without black bars.
@property (readonly, nullable) CGImageRef still;
@end

NS_ASSUME_NONNULL_END
