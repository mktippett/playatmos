// The versions of an album, behind the "3 Versions" button of its page. Only shows and reports clicks.

#import <Cocoa/Cocoa.h>
#import "Library.h"

NS_ASSUME_NONNULL_BEGIN

@interface VersionList : NSViewController
/// viewed: the one whose page is open.  picture: its cover.
- (void)showVersionsOf:(LibraryAlbum *)viewed in:(Library *)library picture:(NSImage *_Nullable (^)(LibraryAlbum *))picture;
@property (copy, nullable) void (^onShow)(LibraryAlbum *), (^onFinder)(LibraryAlbum *);
- (NSMenu *)menuFor:(NSInteger)row;         // of a right click: everything
@property (readonly) NSString *summary;     // for tests
@end

NS_ASSUME_NONNULL_END
