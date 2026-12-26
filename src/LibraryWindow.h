// The library's window: a grid of covers with search and sorting, for music or for films. Reports what to play; main.m plays it.

#import <Cocoa/Cocoa.h>
#import "Library.h"
#import "PlayerBar.h"

NS_ASSUME_NONNULL_BEGIN

@interface LibraryWindow : NSObject
/// `prefs` keeps the section and the sort orders (nil: not remembered).
- (instancetype)initWithMusic:(Library *)music movies:(Library *)movies prefs:(nullable NSUserDefaults *)prefs tokenFile:(NSString *)tokenFile;
@property (readonly) NSWindow *window;
@property (copy, nullable) void (^onPlay)(NSArray<NSURL *> *, BOOL add, BOOL film);   // add: queue it
/// Play these from a track of the first one on.
@property (copy, nullable) void (^onPlayTrack)(NSArray<NSURL *> *, NSUInteger track);
/// The film as listed under Movies, nil if it isn't.
- (nullable LibraryAlbum *)filmAt:(NSString *)path;
@property (readonly) PlayerBar *bar;
@property (nonatomic) BOOL barShown;     // along the bottom
@property (readonly) BOOL hasFolders;    // in either section
@property (nonatomic, copy, nullable) NSString *playingPath;    // of the open item; its album is marked
@property (nonatomic) NSUInteger playingTrack;                  // in it, NSNotFound: none
/// How much of a film has been watched, 0 to 1; asked when the grid is drawn.
@property (copy, nullable) double (^watched)(NSString *path);
- (void)show;            // and look for changes
- (void)find;            // to the search field
- (void)addFolder;       // asks which
@end

NS_ASSUME_NONNULL_END
