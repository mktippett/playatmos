// The bar along the bottom of the library: what is playing, and its controls. Display only; main.m plays.

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@interface PlayerBar : NSView
- (void)showTitle:(NSString *)title detail:(NSString *)detail format:(nullable NSString *)format cover:(nullable NSImage *)cover film:(BOOL)film;
/// Seconds, of the track (or the file, if it has none).  length 0: not known yet.
- (void)showTime:(double)t of:(double)length playing:(BOOL)playing volume:(float)volume;
- (void)enablePrevious:(BOOL)previous next:(BOOL)next;
@property (copy, nullable) void (^onPlayPause)(void), (^onPrevious)(void), (^onNext)(void);
@property (copy, nullable) void (^onOpen)(void);          // a click anywhere else: the album's page, or the player
@property (copy, nullable) void (^onQueue)(NSView *button);   // not for films: their button does the same as a click on the bar
@property (nonatomic) BOOL opensAlbum;                    // what the click does, for the tooltip
@property (copy, nullable) void (^onSeek)(double t);
@property (copy, nullable) void (^onVolume)(float v);
@property (readonly) NSString *summary;                   // for tests
@end

NS_ASSUME_NONNULL_END
