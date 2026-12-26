// The library's window: a grid of covers with search and sorting, for music or for films. Reports what to play; main.m plays it.

#import <Cocoa/Cocoa.h>
#import "Library.h"

NS_ASSUME_NONNULL_BEGIN

@interface LibraryWindow : NSObject
/// `prefs` keeps the section and the sort orders (nil: not remembered).
- (instancetype)initWithMusic:(Library *)music movies:(Library *)movies prefs:(nullable NSUserDefaults *)prefs tokenFile:(NSString *)tokenFile;
@property (readonly) NSWindow *window;
@property (copy, nullable) void (^onPlay)(NSArray<NSURL *> *, BOOL add);   // add: queue it
@property (nonatomic, copy, nullable) NSString *playingPath;    // of the open item; its album is marked
/// How much of a film has been watched, 0 to 1; asked when the grid is drawn.
@property (copy, nullable) double (^watched)(NSString *path);
- (void)show;            // and look for changes
- (void)addFolder;       // asks which
@end

NS_ASSUME_NONNULL_END
