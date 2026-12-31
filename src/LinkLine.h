// A line of text with names that can be clicked: on an album's page the artist, the facts below, and the composers over and in the
// track list. (A text field handles links only while its text can be selected, and then takes the keyboard from the track list.)

#import <Cocoa/Cocoa.h>
#import "Library.h"

NS_ASSUME_NONNULL_BEGIN

@interface LinkLine : NSView
@property (nonatomic) BOOL quiet;   // names look like the rest, underlined under the mouse; clicks beside them go to what lies below
- (instancetype)initWithSize:(CGFloat)size color:(NSColor *)color lines:(NSUInteger)lines;
@property (readonly) NSString *text;
- (void)showText:(NSString *)text links:(NSArray<LibraryFilter *> *)links;
@property (copy, nullable) void (^onClick)(LibraryFilter *);
@property (readonly) NSArray<LibraryFilter *> *links;
- (nullable LibraryFilter *)linkAt:(NSPoint)p;
- (NSRect)rectOf:(LibraryFilter *)link;   // its first line; empty if it is cut off
@end

NS_ASSUME_NONNULL_END
