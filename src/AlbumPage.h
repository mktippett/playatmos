// The page of one album inside the library: cover, details and tracks. Only shows and reports clicks.

#import <Cocoa/Cocoa.h>
#import "Library.h"

NS_ASSUME_NONNULL_BEGIN

@interface AlbumPage : NSView
/// playing: the open item's path and track, to mark it.
/// artists, year, labels: what can be clicked, with ranges in the album's artist, year and label. composers: the same for a composer tag.
- (void)showAlbum:(LibraryAlbum *)a artists:(NSArray<LibraryFilter *> *)artists year:(nullable LibraryFilter *)year labels:(NSArray<LibraryFilter *> *)labels composers:(NSArray<LibraryFilter *> *(^)(NSString *tag))composers cover:(nullable NSImage *)cover playing:(nullable NSString *)path track:(NSUInteger)track;
@property (readonly, nullable) LibraryAlbum *album;
@property (copy, nullable) NSString *versions;   // title of the button that lists them, nil: no button; set before showAlbum:
@property (copy, nullable) void (^onVersions)(NSView *button);
@property (nonatomic) BOOL hasBooklet;           // shows the button for it
@property (copy, nullable) void (^onBooklet)(NSView *button);
@property (copy, nullable) NSString *search;     // marks the tracks it finds; set before showAlbum:
@property (copy, nullable) NSIndexSet *marked;   // without a search: the tracks of the composer shown; set before showAlbum:
- (void)selectFirstFound;                       // so that Return plays it
- (void)scrollToPlaying;
@property (nonatomic, copy, null_resettable) NSString *backTitle;   // where the button at the top leads; nil: "Albums"
@property (copy, nullable) void (^onBack)(void);
@property (copy, nullable) NSMenu *_Nullable (^onMenu)(void);   // for a right click on the cover
@property (copy, nullable) void (^onFilter)(LibraryFilter *);
@property (copy, nullable) void (^onPlay)(BOOL add);
@property (copy, nullable) void (^onTrack)(NSUInteger disc, NSUInteger track);
@property (readonly) NSView *keyView;       // the list, for the keyboard
@property (readonly) NSString *summary;     // for tests
@end

NS_ASSUME_NONNULL_END
