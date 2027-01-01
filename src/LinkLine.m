#import "LinkLine.h"

@implementation LinkLine {
    NSTextStorage *_text;
    NSLayoutManager *_layout;
    NSTextContainer *_box;
    LibraryFilter *_pressed, *_under;   // _under: the mouse, if quiet
    NSRect _pressedRect;   // in the window
    NSFont *_font;
    NSColor *_color;
}
- (instancetype)initWithSize:(CGFloat)size color:(NSColor *)color lines:(NSUInteger)lines {
    if (!(self = [super initWithFrame:NSZeroRect])) return nil;
    _font = [NSFont systemFontOfSize:size];
    _color = color;
    _links = @[];
    _text = [NSTextStorage new];
    _layout = [NSLayoutManager new];
    _box = [[NSTextContainer alloc] initWithSize:NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX)];
    _box.lineFragmentPadding = 0;
    _box.maximumNumberOfLines = lines;
    _box.lineBreakMode = NSLineBreakByTruncatingTail;
    [_text addLayoutManager:_layout];
    [_layout addTextContainer:_box];
    [self setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    [self setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationVertical];
    return self;
}
- (NSString *)text { return _text.string; }
- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }   // like the covers
- (void)showText:(NSString *)text links:(NSArray<LibraryFilter *> *)links {
    NSMutableAttributedString *s = [[NSMutableAttributedString alloc] initWithString:text attributes:@{ NSFontAttributeName: _font, NSForegroundColorAttributeName: _color }];
    if (!_quiet) for (LibraryFilter *l in links) [s addAttribute:NSForegroundColorAttributeName value:NSColor.controlAccentColor range:l.range];
    _links = links;
    self.toolTip = links.count ? [text stringByAppendingFormat:@"\nClick %@ to see all its albums", links[0].kind == LibraryFilterArtist || links[0].kind == LibraryFilterComposer ? @"a name" : links[0].kind == LibraryFilterLabel ? @"the label" : links.count > 1 ? @"the year or label" : @"the year"] : text;   // the text may be cut off
    self.accessibilityElement = YES;
    self.accessibilityRole = NSAccessibilityStaticTextRole;
    self.accessibilityValue = text;
    NSMutableArray *actions = [NSMutableArray array];
    __weak LinkLine *ws = self;
    for (LibraryFilter *l in links)
        [actions addObject:[[NSAccessibilityCustomAction alloc] initWithName:[@"Show " stringByAppendingString:l.albums] handler:^BOOL { LinkLine *v = ws; if (v.onClick) v.onClick(l); return YES; }]];
    self.accessibilityCustomActions = actions;
    if ([s isEqualToAttributedString:_text]) return;
    [_text setAttributedString:s];
    [self invalidateIntrinsicContentSize];
    [self.window invalidateCursorRectsForView:self];
    self.needsDisplay = YES;
}
- (NSSize)intrinsicContentSize {
    CGFloat w = ceil(_text.size.width) + 1;
    _box.size = NSMakeSize(self.bounds.size.width > 0 ? MIN(w, self.bounds.size.width) : w, CGFLOAT_MAX);
    [_layout ensureLayoutForTextContainer:_box];
    return NSMakeSize(w, ceil(NSMaxY([_layout usedRectForTextContainer:_box])));
}
- (void)setFrameSize:(NSSize)s {
    BOOL other = s.width != self.frame.size.width;
    [super setFrameSize:s];
    if (!other) return;
    _box.size = NSMakeSize(s.width, CGFLOAT_MAX);
    [self invalidateIntrinsicContentSize];   // may need another line now
    [self.window invalidateCursorRectsForView:self];
    self.needsDisplay = YES;
}
- (void)drawRect:(NSRect)r { [_layout drawGlyphsForGlyphRange:[_layout glyphRangeForTextContainer:_box] atPoint:NSZeroPoint]; }
- (void)eachRectOf:(LibraryFilter *)l do:(void (^)(NSRect))f {
    NSRange g = NSIntersectionRange([_layout glyphRangeForCharacterRange:l.range actualCharacterRange:NULL], [_layout glyphRangeForTextContainer:_box]);
    if (g.length) [_layout enumerateEnclosingRectsForGlyphRange:g withinSelectedGlyphRange:NSMakeRange(NSNotFound, 0) inTextContainer:_box usingBlock:^(NSRect r, BOOL *stop) {
        r = NSIntersectionRect(r, self.bounds);
        if (!NSIsEmptyRect(r)) f(r);
    }];
}
- (NSRect)rectOf:(LibraryFilter *)link {
    __block NSRect first = NSZeroRect;
    [self eachRectOf:link do:^(NSRect r) { if (NSIsEmptyRect(first)) first = r; }];
    return first;
}
- (LibraryFilter *)linkAt:(NSPoint)p {
    __block LibraryFilter *hit = nil;
    for (LibraryFilter *l in _links) [self eachRectOf:l do:^(NSRect r) { if (NSPointInRect(p, r)) hit = l; }];
    return hit;
}
- (NSView *)hitTest:(NSPoint)p { return _quiet && ![self linkAt:[self convertPoint:p fromView:self.superview]] ? nil : [super hitTest:p]; }
- (CGFloat)firstBaselineOffsetFromTop {
    if (!_text.length) return 0;
    [_layout ensureLayoutForTextContainer:_box];
    return NSMinY([_layout lineFragmentRectForGlyphAtIndex:0 effectiveRange:NULL]) + [_layout locationForGlyphAtIndex:0].y;
}
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *a in self.trackingAreas.copy) if (a.owner == self) [self removeTrackingArea:a];
    if (_quiet) [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect options:NSTrackingMouseEnteredAndExited | NSTrackingMouseMoved | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect
                                                                     owner:self userInfo:nil]];
}
- (void)setUnder:(nullable LibraryFilter *)l {
    if (l == _under) return;
    _under = l;
    [_layout removeTemporaryAttribute:NSUnderlineStyleAttributeName forCharacterRange:NSMakeRange(0, _text.length)];
    if (l) [_layout addTemporaryAttribute:NSUnderlineStyleAttributeName value:@(NSUnderlineStyleSingle) forCharacterRange:l.range];
    self.needsDisplay = YES;
}
- (void)mouseEntered:(NSEvent *)e { [self mouseMoved:e]; }
- (void)mouseMoved:(NSEvent *)e { if (_quiet) [self setUnder:[self linkAt:[self convertPoint:e.locationInWindow fromView:nil]]]; }
- (void)mouseExited:(NSEvent *)e { if (_quiet) [self setUnder:nil]; }
- (void)resetCursorRects { for (LibraryFilter *l in _links) [self eachRectOf:l do:^(NSRect r) { [self addCursorRect:r cursor:NSCursor.pointingHandCursor]; }]; }
- (void)mouseDown:(NSEvent *)e {
    _pressed = [self linkAt:[self convertPoint:e.locationInWindow fromView:nil]];
    if (!_pressed || !_quiet) return;
    // In a list that is filled again meanwhile (during a scan), this line is replaced, and AppKit would drop the release: wait for it here.
    _pressedRect = [self convertRect:[self rectOf:(LibraryFilter *_Nonnull)_pressed] toView:nil];
    __attribute__((objc_precise_lifetime)) LinkLine *me = self;
    NSEvent *up = [self.window nextEventMatchingMask:NSEventMaskLeftMouseUp];
    if (up) [me mouseUp:up];
}
- (void)mouseUp:(NSEvent *)e {
    LibraryFilter *l = _pressed;
    _pressed = nil;
    if (!self.window) {   // replaced
        if (l && NSPointInRect(e.locationInWindow, _pressedRect) && _onClick) _onClick(l);
        return;
    }
    LibraryFilter *now = [self linkAt:[self convertPoint:e.locationInWindow fromView:nil]];   // another object if the page was filled again meanwhile
    if (l && now && [now.name isEqualToString:l.name] && NSEqualRanges(now.range, l.range) && _onClick) _onClick(now);
}
@end
