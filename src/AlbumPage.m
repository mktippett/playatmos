#import "AlbumPage.h"
#import "LinkLine.h"
#import "TrackList.h"
#import "Tracks.h"

@implementation AlbumPage {
    LinkLine *_artist, *_facts, *_composer;   // _composer: over the tracks, if it is the same for all
    NSImageView *_cover;
    NSTextField *_title;
    NSButton *_versionsButton, *_bookletButton, *_back;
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
    _bookletButton = button(@"Booklet", @"book", self, @selector(booklet:));
    _bookletButton.toolTip = @"Open the album's booklet";
    _bookletButton.hidden = YES;
    NSStackView *buttons = [NSStackView stackViewWithViews:@[play, button(@"Add to Queue", @"text.badge.plus", self, @selector(queue:)), _bookletButton]];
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
    _composer = [[LinkLine alloc] initWithSize:12 color:NSColor.secondaryLabelColor lines:2];
    _list = [TrackListView new];
    __weak AlbumPage *ws = self;
    _artist.onClick = _facts.onClick = _composer.onClick = ^(LibraryFilter *f) { AlbumPage *s = ws; if (s.onFilter) s.onFilter(f); };
    _list.onLink = _artist.onClick;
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

- (void)showAlbum:(LibraryAlbum *)a artists:(NSArray<LibraryFilter *> *)artists year:(LibraryFilter *)year labels:(NSArray<LibraryFilter *> *)labels composers:(NSArray<LibraryFilter *> *(^)(NSString *))composers cover:(NSImage *)cover playing:(NSString *)path track:(NSUInteger)track {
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
    [_facts showText:[f componentsJoinedByString:@" · "] links:[links copy]];
    _cover.image = cover ?: [[NSImage imageWithSystemSymbolName:@"music.note" accessibilityDescription:@"No cover"]
                             imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:64 weight:NSFontWeightLight]];
    _cover.imageAlignment = cover ? NSImageAlignTopLeft : NSImageAlignCenter;
    NSString *common = a.composerOfAll;
    BOOL shown = common && ![common isEqualToString:a.artist ?: @""];
    NSString *by = @"Composed by ";
    [links removeAllObjects];
    if (shown) for (LibraryFilter *l in composers((NSString *_Nonnull)common)) [links addObject:[l movedBy:by.length]];
    [_composer showText:shown ? [by stringByAppendingString:(NSString *_Nonnull)common] : @"" links:[links copy]];
    _composer.hidden = !shown;
    (shown ? _listUnderCover : _listUnderComposer).active = NO;
    (shown ? _listUnderComposer : _listUnderCover).active = YES;
    NSArray<ListRow *> *rows = [self rowsPlaying:path track:track];
    for (ListRow *r in rows) if (r.note) r.links = composers((NSString *_Nonnull)r.note);   // the notes here are always composers
    _list.rows = rows;
}
- (NSArray<ListRow *> *)rowsPlaying:(NSString *)path track:(NSUInteger)track {
    NSMutableArray<ListRow *> *rows = [NSMutableArray array];
    const BOOL searched = _search.length > 0;   // a search says more than the filter it was made in
    NSIndexSet *found = searched ? [_album allTracksMatching:(NSString *_Nonnull)_search] : _marked;   // counted through all discs
    const NSUInteger first = searched ? [_album firstTrackMatching:(NSString *_Nonnull)_search] : _marked ? _marked.firstIndex : NSNotFound;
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
            _album.composerOfAll ? nil : disc.composerOfAll;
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
            r.inWork = work.length > 0;
            r.note = composers[k].length ? composers[k] : nil;
            r.playing = open && k == track;
            r.found = [found containsIndex:before + k];
            r.firstFound = before + k == first;
        }
        before += t.count;
    }
    return rows;
}
- (BOOL)hasBooklet { return !_bookletButton.hidden; }
- (void)setHasBooklet:(BOOL)b { _bookletButton.hidden = !b; }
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
            _composer.hidden ? @"" : [_composer.text stringByAppendingString:@" | "], [r componentsJoinedByString:@", "]];
}

- (void)back:(id)s { if (_onBack) _onBack(); }
- (void)play:(id)s { if (_onPlay) _onPlay(NO); }
- (void)queue:(id)s { if (_onPlay) _onPlay(YES); }
- (void)versions:(id)s { if (_onVersions) _onVersions(_versionsButton); }
- (void)booklet:(id)s { if (_onBooklet) _onBooklet(_bookletButton); }
- (NSMenu *)menuForEvent:(NSEvent *)e {   // the cover has no menu of its own and passes the click on
    return _onMenu && NSPointInRect([self convertPoint:e.locationInWindow fromView:nil], _cover.frame) ? _onMenu() : [super menuForEvent:e];
}
@end
