// Tracks within one media file: from a cue sheet, or the container's chapters.
// Playing a track is only a seek, so nothing here touches the audio path.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface MediaTrack : NSObject
@property (readonly) int number;
@property (readonly) NSString *title;
@property (readonly, nullable) NSString *performer;   // nil: same as the album's
@property BOOL untitled;                               // `title` only stands in: the cue sheet has none
@property (readonly) double start;                    // seconds, player time
@property (copy, nullable) NSString *composer;         // as in the tag or cue sheet; for people: trackComposers
- (instancetype)initWithNumber:(int)number title:(NSString *)title performer:(nullable NSString *)performer start:(double)start;
@end

/// Index of the track playing at time t (the first one before its start), NSNotFound if there are none.
NSUInteger trackIndexAt(NSArray<MediaTrack *> *tracks, double t);

/// For each track the work it belongs to, @"" if none: the longest text before a ": " that it shares
/// with a neighbor ("Quartet No. 9: I. Allegro", "Quartet No. 9: II. Andante").
NSArray<NSString *> *trackWorks(NSArray<MediaTrack *> *tracks);

/// An artist tag as shown: one space after each ";" and none before it, however the tag has it.
NSString *_Nullable spacedNames(NSString *_Nullable tag);
/// A composer tag as shown: "A; B" -> "A, B", without dates of birth and death; nil if there is nothing in it.
NSString *_Nullable composerNames(NSString *_Nullable tag);
/// Whether a composer tag holds exactly one name.
BOOL isOneComposer(NSString *_Nullable tag);
/// For each track its composer as shown, @"" if unknown; empty if none is known. The album's tag counts for all
/// tracks only if it is a single name: a list doesn't say who wrote which.
NSArray<NSString *> *trackComposers(NSArray<MediaTrack *> *tracks, NSString *_Nullable albumTag);
/// The one composer of all tracks, else `albumNames` if nothing is known for single tracks, else nil.
NSString *_Nullable commonComposer(NSArray<NSString *> *composers, NSString *_Nullable albumNames);
/// What a list says of composers that differ, @"" for nothing: at each track, and in `headings` at the first track
/// of each work for the work. From trackComposers and trackWorks.
NSArray<NSString *> *composerNotes(NSArray<NSString *> *composers, NSArray<NSString *> *works, NSArray<NSString *> *_Nonnull *_Nonnull headings);

/// A folder for one disc of a set, by its name: "disc1", "CD 2", "02".
BOOL isDiscFolder(NSString *folder);
/// The folder's name if what was opened is the disc of a set: such a folder, or the one file of the disc in it.
NSString *_Nullable discName(NSString *path, BOOL albumFile);
/// The file or folder name; for the disc of a set with the album's: "Box Set · disc1". Goes by the path alone.
NSString *shownName(NSString *path);

/// The year in a date tag ("1984", "1984-02-17", "19840217", "17/02/1984"), nil if there is none.
NSString *_Nullable yearIn(NSString *_Nullable date);

/// A cue sheet that describes one audio file.
@interface CueSheet : NSObject
@property (readonly) NSString *path;        // the .cue
@property (readonly) NSString *audioPath;
@property (readonly, nullable) NSString *title, *performer, *year, *label, *composer;   // year: REM DATE; label: REM LABEL; composer: SONGWRITER
@property (readonly) NSArray<MediaTrack *> *tracks;   // of a disc image: times may be wrong, and there may be none

/// Open a .cue. The audio file is looked up by name in the cue's own folder; fails if it
/// isn't there or the sheet spans several files.
+ (nullable instancetype)sheetWithPath:(NSString *)path error:(NSError **)error;
/// The cue sheet lying next to an audio file (same name, .cue) if it describes that file.
+ (nullable instancetype)sheetBesideAudio:(NSString *)audioPath;
/// `*unread`: there may be one, but the folder or the sheet could not be read.
+ (nullable instancetype)sheetBesideAudio:(NSString *)audioPath unread:(BOOL *)unread;
@end

/// "4:39", "1:07:11"
NSString *trackClock(double seconds);

NS_ASSUME_NONNULL_END
