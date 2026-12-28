#import "PlayerBar.h"
#import "Tracks.h"

@implementation PlayerBar {
    NSImageView *_cover;
    NSTextField *_title, *_detail, *_format, *_now, *_length;
    NSButton *_previous, *_play, *_next, *_open;
    NSSlider *_time, *_volume;
    double _seconds;
    BOOL _film;
}

static NSImage *symbol(NSString *name, NSString *what, CGFloat size) {
    return [[NSImage imageWithSystemSymbolName:name accessibilityDescription:what] imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:size weight:NSFontWeightRegular]];
}
- (NSButton *)button:(NSString *)name tip:(NSString *)tip size:(CGFloat)size action:(SEL)a {
    NSButton *b = [NSButton buttonWithImage:symbol(name, tip, size) target:self action:a];
    b.bordered = NO;
    b.toolTip = tip;
    b.refusesFirstResponder = YES;   // the keys stay with the grid
    return b;
}
static NSTextField *label(CGFloat size, NSColor *color) {
    NSTextField *l = [NSTextField labelWithString:@""];
    l.font = [NSFont monospacedDigitSystemFontOfSize:size weight:NSFontWeightRegular];
    l.textColor = color;
    l.lineBreakMode = NSLineBreakByTruncatingTail;
    [l setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    return l;
}

- (instancetype)initWithFrame:(NSRect)r {
    if (!(self = [super initWithFrame:r])) return nil;
    self.wantsLayer = YES;
    self.layer.backgroundColor = [NSColor colorWithWhite:0.15 alpha:1].CGColor;
    _cover = [NSImageView new];
    _cover.imageScaling = NSImageScaleProportionallyUpOrDown;
    _cover.contentTintColor = NSColor.secondaryLabelColor;
    [_cover unregisterDraggedTypes];
    _title = label(13, NSColor.labelColor);
    _title.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
    _detail = label(12, NSColor.secondaryLabelColor);
    _format = label(11, [NSColor colorWithWhite:1 alpha:0.45]);
    NSStackView *text = [NSStackView stackViewWithViews:@[_title, _detail, _format]];   // empty lines are left out
    text.orientation = NSUserInterfaceLayoutOrientationVertical;
    text.alignment = NSLayoutAttributeLeading;
    text.spacing = 2;
    _now = label(11, NSColor.secondaryLabelColor);
    _now.alignment = NSTextAlignmentRight;
    _length = label(11, NSColor.secondaryLabelColor);
    _previous = [self button:@"backward.end.fill" tip:@"Previous (⌘←)" size:14 action:@selector(previous:)];
    _play = [self button:@"play.fill" tip:@"Play or Pause (Space)" size:22 action:@selector(playPause:)];
    _next = [self button:@"forward.end.fill" tip:@"Next (⌘→)" size:14 action:@selector(next:)];
    _open = [self button:@"list.bullet" tip:@"Queue" size:14 action:@selector(pressed:)];
    self.opensAlbum = NO;
    _time = [NSSlider sliderWithValue:0 minValue:0 maxValue:1 target:self action:@selector(seek:)];
    _time.continuous = NO;           // seeks once, where it is let go
    _volume = [NSSlider sliderWithValue:1 minValue:0 maxValue:1 target:self action:@selector(volume:)];
    _volume.toolTip = @"Volume";
    _time.accessibilityLabel = @"Position";
    _volume.accessibilityLabel = @"Volume";
    for (NSSlider *s in @[_time, _volume]) { s.controlSize = NSControlSizeSmall; s.refusesFirstResponder = YES; }
    NSImageView *speaker = [NSImageView imageViewWithImage:symbol(@"speaker.wave.2.fill", @"Volume", 11)];
    speaker.contentTintColor = NSColor.secondaryLabelColor;
    NSView *line = [NSView new];
    line.wantsLayer = YES;
    line.layer.backgroundColor = [NSColor colorWithWhite:1 alpha:0.12].CGColor;
    for (NSView *v in @[line, _cover, text, _previous, _play, _next, _now, _time, _length, speaker, _volume, _open]) { v.translatesAutoresizingMaskIntoConstraints = NO; [self addSubview:v]; }
    NSLayoutConstraint *wide = [_time.widthAnchor constraintEqualToAnchor:self.widthAnchor multiplier:0.34];
    [NSLayoutConstraint activateConstraints:@[
        [line.topAnchor constraintEqualToAnchor:self.topAnchor], [line.heightAnchor constraintEqualToConstant:1],
        [line.leadingAnchor constraintEqualToAnchor:self.leadingAnchor], [line.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [_cover.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:14], [_cover.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_cover.widthAnchor constraintEqualToConstant:52], [_cover.heightAnchor constraintEqualToConstant:52],
        [text.leadingAnchor constraintEqualToAnchor:_cover.trailingAnchor constant:12], [text.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [text.trailingAnchor constraintLessThanOrEqualToAnchor:_now.leadingAnchor constant:-8],
        [_play.centerXAnchor constraintEqualToAnchor:self.centerXAnchor], [_play.centerYAnchor constraintEqualToAnchor:self.topAnchor constant:25], [_play.widthAnchor constraintEqualToConstant:32],
        [_previous.centerYAnchor constraintEqualToAnchor:_play.centerYAnchor], [_previous.trailingAnchor constraintEqualToAnchor:_play.leadingAnchor constant:-20],
        [_next.centerYAnchor constraintEqualToAnchor:_play.centerYAnchor], [_next.leadingAnchor constraintEqualToAnchor:_play.trailingAnchor constant:20],
        wide, [_time.centerXAnchor constraintEqualToAnchor:self.centerXAnchor], [_time.centerYAnchor constraintEqualToAnchor:self.bottomAnchor constant:-17],
        [_now.trailingAnchor constraintEqualToAnchor:_time.leadingAnchor constant:-8], [_now.widthAnchor constraintEqualToConstant:50], [_now.centerYAnchor constraintEqualToAnchor:_time.centerYAnchor],
        [_length.leadingAnchor constraintEqualToAnchor:_time.trailingAnchor constant:8], [_length.widthAnchor constraintEqualToConstant:50], [_length.centerYAnchor constraintEqualToAnchor:_time.centerYAnchor],
        [_open.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-20], [_open.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_volume.trailingAnchor constraintEqualToAnchor:_open.leadingAnchor constant:-16], [_volume.widthAnchor constraintEqualToConstant:64], [_volume.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [speaker.trailingAnchor constraintEqualToAnchor:_volume.leadingAnchor constant:-6], [speaker.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
    ]];
    return self;
}

- (void)showTitle:(NSString *)title detail:(NSString *)detail format:(NSString *)format cover:(NSImage *)cover film:(BOOL)film {
    _title.stringValue = title;
    _detail.stringValue = detail;
    _format.stringValue = format ?: @"";
    for (NSTextField *l in @[_title, _detail, _format]) { l.hidden = !l.stringValue.length; l.toolTip = l.stringValue; }   // they may be cut off
    if (film != _film) {
        _film = film;
        NSString *tip = film ? @"Show or hide the player" : @"Queue";
        _open.image = symbol(film ? @"rectangle.expand.vertical" : @"list.bullet", tip, 14);
        _open.toolTip = tip;
    }
    _cover.image = cover ?: symbol(film ? @"film" : @"music.note", @"No cover", 24);
}
- (void)showTime:(double)t of:(double)length playing:(BOOL)playing volume:(float)volume {
    _seconds = length;
    if (!_time.cell.isHighlighted) _time.doubleValue = length > 0 ? t / length : 0;   // not from under the mouse
    if (!_volume.cell.isHighlighted) _volume.floatValue = volume;
    _time.enabled = length > 0;
    _now.stringValue = length > 0 ? trackClock(t) : @"";
    _length.stringValue = length > 0 ? trackClock(length) : @"";
    _time.accessibilityValueDescription = length > 0 ? [NSString stringWithFormat:@"%@ of %@", trackClock(t), trackClock(length)] : nil;
    NSString *name = playing ? @"pause.fill" : @"play.fill";
    if (![_play.identifier isEqualToString:name]) { _play.identifier = name; _play.image = symbol(name, playing ? @"Pause" : @"Play", 22); }
}
- (void)enablePrevious:(BOOL)previous next:(BOOL)next { _previous.enabled = previous; _next.enabled = next; }
- (NSString *)summary { return [NSString stringWithFormat:@"%@ | %@ | %@ | %@ | %@", _title.stringValue, _detail.stringValue, _format.stringValue, _length.stringValue, [_play.identifier hasPrefix:@"pause"] ? @"playing" : @"paused"]; }

- (void)playPause:(id)s { if (_onPlayPause) _onPlayPause(); }
- (void)previous:(id)s { if (_onPrevious) _onPrevious(); }
- (void)next:(id)s { if (_onNext) _onNext(); }
- (void)open:(id)s { if (_onOpen) _onOpen(); }
- (void)pressed:(id)s { if (_film) [self open:s]; else if (_onQueue) _onQueue(_open); }
- (void)setOpensAlbum:(BOOL)b { _opensAlbum = b; self.toolTip = b ? @"Show the album, or go back" : @"Show or hide the player"; }
- (void)seek:(id)s { if (_onSeek) _onSeek(_time.doubleValue * _seconds); }
- (void)volume:(id)s { if (_onVolume) _onVolume(_volume.floatValue); }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
// Labels and the cover don't take clicks: they are the bar's.
- (NSView *)hitTest:(NSPoint)p {
    NSView *v = [super hitTest:p];
    return !v || [v isKindOfClass:NSButton.class] || [v isKindOfClass:NSSlider.class] ? v : self;
}
- (void)mouseDown:(NSEvent *)e {}
- (void)mouseUp:(NSEvent *)e { if (e.clickCount < 2 && NSPointInRect([self convertPoint:e.locationInWindow fromView:nil], self.bounds)) [self open:nil]; }
@end
