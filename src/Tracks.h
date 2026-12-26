// Tracks within one media file: from a cue sheet, or the container's chapters.
// Playing a track is only a seek, so nothing here touches the audio path.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface MediaTrack : NSObject
@property (readonly) int number;
@property (readonly) NSString *title;
@property (readonly, nullable) NSString *performer;   // nil: same as the album's
@property (readonly) double start;                    // seconds, player time
- (instancetype)initWithNumber:(int)number title:(NSString *)title performer:(nullable NSString *)performer start:(double)start;
@end

/// Index of the track playing at time t (the first one before its start), NSNotFound if there are none.
NSUInteger trackIndexAt(NSArray<MediaTrack *> *tracks, double t);

/// For each track the work it belongs to, @"" if none: the longest text before a ": " that it shares
/// with a neighbor ("Quartet No. 9: I. Allegro", "Quartet No. 9: II. Andante").
NSArray<NSString *> *trackWorks(NSArray<MediaTrack *> *tracks);

/// A folder for one disc of a set, by its name: "disc1", "CD 2", "02".
BOOL isDiscFolder(NSString *folder);
/// The file or folder name; for the disc of a set with the album's: "Box Set · disc1".
NSString *shownName(NSString *path);

/// The year in a date tag ("1984", "1984-02-17", "19840217", "17/02/1984"), nil if there is none.
NSString *_Nullable yearIn(NSString *_Nullable date);

/// A cue sheet that describes one audio file.
@interface CueSheet : NSObject
@property (readonly) NSString *path;        // the .cue
@property (readonly) NSString *audioPath;
@property (readonly, nullable) NSString *title, *performer, *year;   // year: REM DATE
@property (readonly) NSArray<MediaTrack *> *tracks;

/// Open a .cue. The audio file is looked up by name in the cue's own folder; fails if it
/// isn't there or the sheet spans several files.
+ (nullable instancetype)sheetWithPath:(NSString *)path error:(NSError **)error;
/// The cue sheet lying next to an audio file (same name, .cue) if it describes that file.
+ (nullable instancetype)sheetBesideAudio:(NSString *)audioPath;
@end

/// "4:39", "1:07:11"
NSString *trackClock(double seconds);

NS_ASSUME_NONNULL_END
