#import "AlbumPage.h"
#import "TrackList.h"
#import "Tracks.h"

// The artist, or the facts below, with names that can be clicked. (A text field handles links only while its text can be
// selected, and then takes the keyboard from the track list.)
@interface LinkLine : NSView
- (instancetype)initWithSize:(CGFloat)size color:(NSColor *)color lines:(NSUInteger)lines;
@property (readonly) NSString *text;
- (void)showText:(NSString *)text links:(NSArray<LibraryFilter *> *)links;
@property (copy, nullable) void (^onClick)(LibraryFilter *);
@property (readonly) NSArray<LibraryFilter *> *links;
- (nullable LibraryFilter *)linkAt:(NSPoint)p;
- (NSRect)rectOf:(LibraryFilter *)link;   // its first line; empty if it is cut off
@end
@implementation LinkLine {
    NSTextStorage *_text;
    NSLayoutManager *_layout;
    NSTextContainer *_box;
    LibraryFilter *_pressed;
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
    for (LibraryFilter *l in links) [s addAttribute:NSForegroundColorAttributeName value:NSColor.controlAccentColor range:l.range];
    _links = links;
    self.toolTip = links.count ? [text stringByAppendingFormat:@"\nClick %@ to see all its albums", links[0].kind == LibraryFilterArtist ? @"a name" : links[0].kind == LibraryFilterLabel ? @"the label" : links.count > 1 ? @"the year or label" : @"the year"] : text;   // the text may be cut off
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
- (void)resetCursorRects { for (LibraryFilter *l in _links) [self eachRectOf:l do:^(NSRect r) { [self addCursorRect:r cursor:NSCursor.pointingHandCursor]; }]; }
- (void)mouseDown:(NSEvent *)e { _pressed = [self linkAt:[self convertPoint:e.locationInWindow fromView:nil]]; }
- (void)mouseUp:(NSEvent *)e {
    LibraryFilter *l = _pressed;
    _pressed = nil;
    LibraryFilter *now = [self linkAt:[self convertPoint:e.locationInWindow fromView:nil]];   // another object if the page was filled again meanwhile
    if (l && now && [now.name isEqualToString:l.name] && NSEqualRanges(now.range, l.range) && _onClick) _onClick(now);
}
@end

@implementation AlbumPage {
    LinkLine *_artist, *_facts;
    NSImageView *_cover;
    NSTextField *_title, *_composer;   // _composer: over the tracks, if it is the same for all
    NSButton *_versionsButton, *_back;
    NSLayoutConstraint *_listUnderCover, *_listUnderComposer;
    TrackListView *_list;
}

static NSButton *button(NSString *title, NSString *symbol, id target, SEL action) {
    NSButton *b = [NSButton buttonWithTitle:title image:[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil] target:target action:action];
    b.refusesFirstResponder = YES;
    return b;
}
static NSTextField *text(CGFloat size, NSFontWeight weight, NSColor *color, NSInteger lines) {
    NSTextField *t = [NSTextField wrappingLabelWithString:@""];
    t.font = [NSFont systemFontOfSize:size weight:weight];
    t.textColor = color;
    t.selectable = NO;
    t.maximumNumberOfLines = lines;
    t.cell.truncatesLastVisibleLine = YES;
    [t setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    return t;
}

- (instancetype)initWithFrame:(NSRect)r {
    if (!(self = [super initWithFrame:r])) return nil;
    NSButton *back = button(@"Albums", @"chevron.left", self, @selector(back:));
    back.bezelStyle = NSBezelStyleRecessed;
    back.showsBorderOnlyWhileMouseInside = YES;
    back.toolTip = @"Back to the albums (Esc)";
    back.keyEquivalent = @"[";
    back.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    _cover = [NSImageView new];
    _cover.imageScaling = NSImageScaleProportionallyUpOrDown;
    _cover.imageAlignment = NSImageAlignTopLeft;
    _cover.contentTintColor = [NSColor colorWithWhite:1 alpha:0.3];
    [_cover unregisterDraggedTypes];   // folders are dropped on the window
    for (NSNumber *o in @[@(NSLayoutConstraintOrientationHorizontal), @(NSLayoutConstraintOrientationVertical)]) {
        [_cover setContentCompressionResistancePriority:1 forOrientation:o.integerValue];
        [_cover setContentHuggingPriority:1 forOrientation:o.integerValue];
    }
    _title = text(24, NSFontWeightBold, NSColor.labelColor, 2);
    _artist = [[LinkLine alloc] initWithSize:16 color:NSColor.labelColor lines:2];
    _facts = [[LinkLine alloc] initWithSize:12 color:NSColor.secondaryLabelColor lines:1];
    NSButton *play = button(@"Play", @"play.fill", self, @selector(play:));
    play.bezelColor = NSColor.controlAccentColor;
    NSStackView *buttons = [NSStackView stackViewWithViews:@[play, button(@"Add to Queue", @"text.badge.plus", self, @selector(queue:)),
                                                             button(@"Show in Finder", @"folder", self, @selector(finder:))]];
    _versionsButton = button(@"", @"square.stack", self, @selector(versions:));   // beside the format, which is what mostly differs
    _versionsButton.imagePosition = NSImageLeading;   // made without a title, it would lie over it
    _versionsButton.controlSize = NSControlSizeSmall;
    _versionsButton.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    _versionsButton.toolTip = @"The same album in other formats or editions";
    NSStackView *facts = [NSStackView stackViewWithViews:@[_facts, _versionsButton]];
    facts.spacing = 10;
    NSStackView *words = [NSStackView stackViewWithViews:@[_title, _artist, facts, buttons]];
    words.orientation = NSUserInterfaceLayoutOrientationVertical;
    words.alignment = NSLayoutAttributeLeading;
    words.spacing = 6;
    [words setCustomSpacing:14 afterView:facts];
    words.detachesHiddenViews = YES;
    _composer = text(12, NSFontWeightRegular, NSColor.secondaryLabelColor, 2);
    _list = [TrackListView new];
    __weak AlbumPage *ws = self;
    _artist.onClick = _facts.onClick = ^(LibraryFilter *f) { AlbumPage *s = ws; if (s.onFilter) s.onFilter(f); };
    _list.onPlay = ^(ListRow *r) { AlbumPage *s = ws; if (s.onTrack) s.onTrack(r.disc, r.track); };
    _back = back;
    for (NSView *v in @[back, _cover, words, _composer, _list]) { v.translatesAutoresizingMaskIntoConstraints = NO; [self addSubview:v]; }
    NSLayoutConstraint *size = [_cover.heightAnchor constraintEqualToConstant:200];
    size.priority = NSLayoutPriorityDefaultHigh;   // smaller in a low window
    _listUnderCover = [_list.topAnchor constraintEqualToAnchor:_cover.bottomAnchor constant:16];
    _listUnderComposer = [_list.topAnchor constraintEqualToAnchor:_composer.bottomAnchor constant:10];
    [NSLayoutConstraint activateConstraints:@[
        [_composer.topAnchor constraintEqualToAnchor:_cover.bottomAnchor constant:14], [_composer.leadingAnchor constraintEqualToAnchor:_cover.leadingAnchor],
        [_composer.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-24],
        [back.topAnchor constraintEqualToAnchor:self.topAnchor], [back.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:18],
        [_cover.topAnchor constraintEqualToAnchor:back.bottomAnchor constant:10], [_cover.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:24],
        size, [_cover.widthAnchor constraintEqualToAnchor:_cover.heightAnchor],
        [_cover.heightAnchor constraintLessThanOrEqualToAnchor:self.heightAnchor multiplier:0.45],
        [words.leadingAnchor constraintEqualToAnchor:_cover.trailingAnchor constant:24], [words.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor constant:-24],
        [words.centerYAnchor constraintEqualToAnchor:_cover.centerYAnchor],
        _listUnderCover, [_list.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_list.trailingAnchor constraintEqualToAnchor:self.trailingAnchor], [_list.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
    ]];
    return self;
}

- (void)showAlbum:(LibraryAlbum *)a artists:(NSArray<LibraryFilter *> *)artists year:(LibraryFilter *)year labels:(NSArray<LibraryFilter *> *)labels cover:(NSImage *)cover playing:(NSString *)path track:(NSUInteger)track {
    if (![a.paths[0] isEqualToString:_album.paths[0]]) _list.rows = @[];   // another album: from the top, nothing selected
    _album = a;
    _title.stringValue = a.title;
    [_artist showText:a.artist ?: @"" links:artists];
    _artist.hidden = !a.artist;
    _versionsButton.title = _versions ?: @"";
    _versionsButton.hidden = !_versions;
    NSMutableArray *f = [NSMutableArray array];
    NSMutableArray<LibraryFilter *> *links = [NSMutableArray array];
    if (a.year) [f addObject:a.year];
    if (year) [links addObject:year];
    if (a.discs.count > 1) [f addObject:[NSString stringWithFormat:@"%lu discs", (unsigned long)a.discs.count]];
    if (a.tracks.count > 1) [f addObject:[NSString stringWithFormat:@"%lu tracks", (unsigned long)a.tracks.count]];
    [f addObject:trackClock(a.duration)];
    if (a.format) [f addObject:a.format];
    if (a.label) {   // last, since it may be long and the end is cut off
        NSUInteger before = [f componentsJoinedByString:@" · "].length + 3;
        for (LibraryFilter *l in labels) [links addObject:[l movedBy:before]];
        [f addObject:a.label];
    }
    [_facts showText:[f componentsJoinedByString:@" · "] links:links];
    _cover.image = cover ?: [[NSImage imageWithSystemSymbolName:@"music.note" accessibilityDescription:@"No cover"]
                             imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:64 weight:NSFontWeightLight]];
    _cover.imageAlignment = cover ? NSImageAlignTopLeft : NSImageAlignCenter;
    NSString *common = [self composerOfAll];
    BOOL shown = common && ![common isEqualToString:a.artist ?: @""];
    _composer.stringValue = shown ? [@"Composed by " stringByAppendingString:(NSString *_Nonnull)common] : @"";
    _composer.toolTip = shown ? common : nil;   // a long list may be cut off
    _composer.hidden = !shown;
    (shown ? _listUnderCover : _listUnderComposer).active = NO;
    (shown ? _listUnderComposer : _listUnderCover).active = YES;
    _list.rows = [self rowsPlaying:path track:track];
}
// Of a set: if it is the same for every disc. Names known only for a whole album with tracks aren't shown: they
// don't say who wrote what.
static NSString *_Nullable composerOf(LibraryAlbum *d) { return commonComposer(d.composers, d.tracks.count ? nil : d.composer); }
- (nullable NSString *)composerOfAll {
    NSMutableArray<NSString *> *each = [NSMutableArray array];
    for (LibraryAlbum *d in _album.discs) [each addObject:composerOf(d) ?: @""];
    return commonComposer(each, nil);
}
- (NSArray<ListRow *> *)rowsPlaying:(NSString *)path track:(NSUInteger)track {
    NSMutableArray<ListRow *> *rows = [NSMutableArray array];
    NSIndexSet *found = [_album allTracksMatching:_search ?: @""];   // counted through all discs
    const NSUInteger first = [_album firstTrackMatching:_search ?: @""];
    NSUInteger before = 0;
    for (NSUInteger d = 0; d < _album.discs.count; d++) {
        LibraryAlbum *disc = _album.discs[d];
        BOOL open = samePath(disc.paths[0], path);
        ListRow *(^add)(ListRowKind, NSString *, NSString *) = ^(ListRowKind kind, NSString *title, NSString *detail) {
            ListRow *r = [ListRow new];
            r.kind = kind; r.title = title; r.detail = detail; r.disc = d;
            [rows addObject:r];
            return r;
        };
        if (_album.discs.count > 1) add(ListRowAlbum, [NSString stringWithFormat:@"Disc %lu", (unsigned long)d + 1], trackClock(disc.duration)).note =
            [self composerOfAll] ? nil : composerOf(disc);
        if (!disc.tracks.count) { add(ListRowTrack, disc.title, trackClock(disc.duration)).playing = open; continue; }   // one file, no tracks in it
        BOOL times = disc.starts.count == disc.tracks.count;   // else from an older index, about to be read again
        NSMutableArray<MediaTrack *> *t = [NSMutableArray array];
        for (NSUInteger k = 0; k < disc.tracks.count; k++)
            [t addObject:[[MediaTrack alloc] initWithNumber:(int)k + 1 title:disc.tracks[k] performer:nil start:times ? disc.starts[k].doubleValue : 0]];
        NSArray<NSString *> *works = trackWorks(t), *workComposers, *composers = composerNotes(disc.composers, works, &workComposers);
        double (^end)(NSUInteger) = ^(NSUInteger k) { return k + 1 < t.count ? t[k + 1].start : disc.duration; };
        for (NSUInteger k = 0; k < t.count; k++) {
            NSString *work = works[k];
            if (work.length && (k == 0 || ![works[k - 1] isEqualToString:work])) {
                NSUInteger e = k;
                while (e + 1 < t.count && [works[e + 1] isEqualToString:work]) e++;
                add(ListRowWork, work, times ? trackClock(end(e) - t[k].start) : @"").note = workComposers[k].length ? workComposers[k] : nil;
            }
            ListRow *r = add(ListRowTrack, work.length ? [t[k].title substringFromIndex:work.length + 2] : t[k].title, times ? trackClock(end(k) - t[k].start) : @"");
            r.number = [NSString stringWithFormat:@"%lu", (unsigned long)k + 1];
            r.track = k;
            r.note = composers[k].length ? composers[k] : nil;
            r.playing = open && k == track;
            r.found = [found containsIndex:before + k];
            r.firstFound = before + k == first;
        }
        before += t.count;
    }
    return rows;
}
- (NSView *)keyView { return _list.keyView; }
- (void)selectFirstFound { [_list selectFirstFound]; }
- (void)scrollToPlaying { [_list scrollToPlaying]; }
- (NSString *)backTitle { return _back.title; }
- (void)setBackTitle:(NSString *)t {
    _back.title = t ?: @"Albums";
    _back.toolTip = t ? @"Back (Esc)" : @"Back to the albums (Esc)";
}
- (NSString *)summary {
    NSMutableArray *r = [NSMutableArray array];
    for (ListRow *x in _list.rows) {
        NSString *by = x.note;
        [r addObject:[NSString stringWithFormat:@"%@%@%@%@ %@", x.playing ? @">" : @"", x.found ? @"*" : @"", x.title, by ? [NSString stringWithFormat:@" (%@)", by] : @"", x.detail]];
    }
    return [NSString stringWithFormat:@"%@ | %@ | %@%@", _title.stringValue, _facts.text,
            _composer.hidden ? @"" : [_composer.stringValue stringByAppendingString:@" | "], [r componentsJoinedByString:@", "]];
}

- (void)back:(id)s { if (_onBack) _onBack(); }
- (void)play:(id)s { if (_onPlay) _onPlay(NO); }
- (void)queue:(id)s { if (_onPlay) _onPlay(YES); }
- (void)versions:(id)s { if (_onVersions) _onVersions(_versionsButton); }
- (void)finder:(id)s { if (_onFinder) _onFinder(); }
@end
