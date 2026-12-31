#import "TrackList.h"

#import "Films.h"
#import "LinkLine.h"
#import "Tracks.h"

@implementation QueueItem
- (instancetype)initWithURL:(NSURL *)url {
    if ((self = [super init])) {
        _url = url;
        NSString *year;
        _name = isFilmFile(url.path) ? filmTitle(url.path, NO, &year) : shownName(url.path);
    }
    return self;
}
@end

@implementation ListRow
- (instancetype)init {
    if ((self = [super init])) { _title = @""; _detail = @""; }
    return self;
}
@end

// Keys the menus use without a modifier (space, left, right) must not end up in the table.
@interface ListTable : NSTableView
@end
@implementation ListTable
- (void)keyDown:(NSEvent *)e {
    if (e.keyCode == 36 || e.keyCode == 76) { [NSApp sendAction:@selector(play:) to:self.target from:self]; return; }   // Return, Enter
    if (![NSApp.mainMenu performKeyEquivalent:e]) [super keyDown:e];
}
@end

@interface PlayingRowView : NSTableRowView
@property BOOL playing, found;
@end
@implementation PlayingRowView
- (void)drawBackgroundInRect:(NSRect)r {
    if (!self.playing && !self.found) return;
    [self.playing ? [NSColor.controlAccentColor colorWithAlphaComponent:0.45] : [NSColor.systemYellowColor colorWithAlphaComponent:0.18] setFill];
    NSRectFillUsingOperation(self.bounds, NSCompositingOperationSourceOver);
}
@end

static const CGFloat kRow = 24, kHeading = 30, kPad = 6;
static CGFloat rowHeight(ListRow *r) { return r.kind == ListRowItem || r.kind == ListRowTrack ? kRow : kHeading; }

@interface TrackListView () <NSTableViewDataSource, NSTableViewDelegate>
@end
@implementation TrackListView {
    NSScrollView *_scroll;
    BOOL _works;   // some row is a work's heading
    ListTable *_table;
}
- (instancetype)initWithFrame:(NSRect)r {
    if (!(self = [super initWithFrame:r])) return nil;
    _rows = @[];
    self.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];   // like the card above it
    self.wantsLayer = YES;
    self.layer.backgroundColor = [NSColor colorWithWhite:0.12 alpha:1].CGColor;
    _table = [[ListTable alloc] initWithFrame:self.bounds];
    NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:@"c"];
    [_table addTableColumn:col];
    _table.headerView = nil;
    _table.style = NSTableViewStylePlain;
    _table.columnAutoresizingStyle = NSTableViewLastColumnOnlyAutoresizingStyle;
    _table.intercellSpacing = NSZeroSize;
    _table.backgroundColor = NSColor.clearColor;
    _table.focusRingType = NSFocusRingTypeNone;
    _table.allowsTypeSelect = NO;
    _table.dataSource = self;
    _table.delegate = self;
    _table.target = self;
    _table.doubleAction = @selector(play:);
    _scroll = [[NSScrollView alloc] initWithFrame:self.bounds];
    _scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _scroll.drawsBackground = NO;
    _scroll.hasVerticalScroller = YES;
    _scroll.autohidesScrollers = YES;
    _scroll.automaticallyAdjustsContentInsets = NO;
    _scroll.contentInsets = NSEdgeInsetsMake(kPad, 0, kPad, 0);
    _scroll.documentView = _table;
    [self addSubview:_scroll];
    return self;
}

- (void)setRows:(NSArray<ListRow *> *)rows {
    ListRow *was = [self playingRow], *picked = _table.selectedRow >= 0 && _table.selectedRow < (NSInteger)_rows.count ? _rows[(NSUInteger)_table.selectedRow] : nil;
    _rows = [rows copy];
    _works = NO;
    for (ListRow *r in _rows) _works |= r.kind == ListRowWork;
    [_table reloadData];   // drops the selection
    for (NSUInteger i = 0; picked && i < _rows.count; i++) {
        ListRow *r = _rows[i];
        if (r.kind != picked.kind || r.item != picked.item || r.track != picked.track || r.disc != picked.disc || ![r.title isEqualToString:picked.title]) continue;
        [_table selectRowIndexes:[NSIndexSet indexSetWithIndex:i] byExtendingSelection:NO];
        break;
    }
    [_table sizeLastColumnToFit];
    ListRow *now = [self playingRow];
    // Follow the music, but leave the list where the user scrolled it otherwise.
    if (now && (now.item != was.item || now.track != was.track || now.disc != was.disc || now.kind != was.kind))
        [_table scrollRowToVisible:(NSInteger)[_rows indexOfObjectIdenticalTo:now]];
}
- (nullable ListRow *)playingRow {
    for (ListRow *r in _rows) if (r.playing) return r;
    return nil;
}
- (NSView *)keyView { return _table; }
- (void)selectFirstFound {
    for (NSUInteger i = 0; i < _rows.count; i++) if (_rows[i].firstFound) {
        [_table selectRowIndexes:[NSIndexSet indexSetWithIndex:i] byExtendingSelection:NO];
        [_table scrollRowToVisible:(NSInteger)i];
        return;
    }
}
- (void)scrollToPlaying {
    ListRow *now = [self playingRow];
    if (now) [_table scrollRowToVisible:(NSInteger)[_rows indexOfObjectIdenticalTo:now]];
}
- (void)setPlaysOnClick:(BOOL)b {
    _playsOnClick = b;
    _table.action = b ? @selector(clicked:) : NULL;
    _table.doubleAction = b ? NULL : @selector(play:);   // else a double click would play twice
}
- (BOOL)isPiece:(ListRow *)r { return _works && r.kind == ListRowTrack && !r.inWork; }   // a work of one track
- (CGFloat)heightOf:(ListRow *)r { return [self isPiece:r] ? kHeading : rowHeight(r); }
- (CGFloat)naturalHeight {
    CGFloat h = 2 * kPad;
    for (ListRow *r in _rows) h += [self heightOf:r];
    return h;
}

- (void)play:(id)s {
    NSInteger k = _table.clickedRow >= 0 ? _table.clickedRow : _table.selectedRow;
    if (k >= 0 && k < (NSInteger)_rows.count && [self tableView:_table shouldSelectRow:k] && self.onPlay) self.onPlay(_rows[(NSUInteger)k]);
}
- (void)clicked:(id)s {
    NSEvent *e = NSApp.currentEvent;
    if (e.type == NSEventTypeLeftMouseUp && e.clickCount > 1) return;   // the rows may have moved since the first
    if (_table.clickedRow >= 0) [self play:s];
}
- (void)clear:(id)s { if (self.onClear) self.onClear(); }

- (NSInteger)numberOfRowsInTableView:(NSTableView *)t { return (NSInteger)_rows.count; }
- (CGFloat)tableView:(NSTableView *)t heightOfRow:(NSInteger)k { return [self heightOf:_rows[(NSUInteger)k]]; }
- (BOOL)tableView:(NSTableView *)t shouldSelectRow:(NSInteger)k {
    ListRowKind kind = _rows[(NSUInteger)k].kind;
    return kind == ListRowItem || kind == ListRowTrack;
}
- (NSTableRowView *)tableView:(NSTableView *)t rowViewForRow:(NSInteger)k {
    PlayingRowView *v = [PlayingRowView new];
    v.playing = _rows[(NSUInteger)k].playing;
    v.found = _rows[(NSUInteger)k].found;
    return v;
}

static NSTextField *label(NSString *s, NSFont *f, NSColor *c) {
    NSTextField *t = [NSTextField labelWithString:s];
    t.font = f;
    t.textColor = c;
    t.lineBreakMode = NSLineBreakByTruncatingTail;
    t.translatesAutoresizingMaskIntoConstraints = NO;
    return t;
}
- (NSView *)tableView:(NSTableView *)tv viewForTableColumn:(NSTableColumn *)col row:(NSInteger)k {
    ListRow *r = _rows[(NSUInteger)k];
    BOOL heading = r.kind != ListRowItem && r.kind != ListRowTrack;
    const CGFloat in = r.inWork ? 20 : 0;
    NSColor *gray = NSColor.secondaryLabelColor, *main = r.past || r.item.problem ? gray : NSColor.labelColor;
    NSFont *f = [NSFont systemFontOfSize:13 weight:heading || r.playing || [self isPiece:r] ? NSFontWeightSemibold : NSFontWeightRegular];
    NSView *v = [NSView new];
    v.toolTip = r.item.problem ?: r.kind == ListRowItem ? r.item.url.path : [[NSArray arrayWithObjects:r.title, r.note, nil] componentsJoinedByString:@"\n"];

    NSTextField *num = label(r.playing ? @"▶" : r.number ?: @"", [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular], r.playing ? NSColor.labelColor : gray);
    num.alignment = NSTextAlignmentRight;
    NSTextField *title = label(r.title, f, main);
    [title setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSView *right;
    if (r.kind == ListRowQueue) {
        NSButton *b = [NSButton buttonWithTitle:@"Clear Upcoming" target:self action:@selector(clear:)];
        b.controlSize = NSControlSizeSmall;
        b.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
        b.translatesAutoresizingMaskIntoConstraints = NO;
        right = b;
    } else right = label(r.detail, [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular], r.playing ? NSColor.labelColor : gray);
    // The time is never cut; the title gives way.
    [right setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    [right setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    for (NSView *s in @[num, title, right]) { [v addSubview:s]; [s.centerYAnchor constraintEqualToAnchor:v.centerYAnchor].active = YES; }
    [NSLayoutConstraint activateConstraints:@[
        [num.leadingAnchor constraintEqualToAnchor:v.leadingAnchor constant:10],
        [num.widthAnchor constraintEqualToConstant:28],
        [title.leadingAnchor constraintEqualToAnchor:v.leadingAnchor constant:r.kind == ListRowWork ? 48 : heading ? 16 : 48 + in],
        [right.trailingAnchor constraintEqualToAnchor:v.trailingAnchor constant:-18],
        [title.trailingAnchor constraintLessThanOrEqualToAnchor:right.leadingAnchor constant:-12],
    ]];
    if (r.note) {   // stays when a long title is cut, but leaves the title some room
        NSView *note;
        if (r.links) {   // also without any: a text field shows the same gray brighter
            LinkLine *l = [[LinkLine alloc] initWithSize:12 color:gray lines:1];
            l.quiet = YES;
            l.translatesAutoresizingMaskIntoConstraints = NO;
            [l showText:(NSString *_Nonnull)r.note links:(NSArray *_Nonnull)r.links];
            __weak TrackListView *ws = self;
            l.onClick = ^(LibraryFilter *f) { TrackListView *s = ws; if (s.onLink) s.onLink(f); };
            note = l;
        } else note = label((NSString *_Nonnull)r.note, [NSFont systemFontOfSize:12], gray);
        [note setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow + 10 forOrientation:NSLayoutConstraintOrientationHorizontal];
        [v addSubview:note];
        NSLayoutConstraint *room = [title.widthAnchor constraintGreaterThanOrEqualToConstant:MIN(ceil(title.intrinsicContentSize.width), 220)];
        room.priority = NSLayoutPriorityDefaultLow + 20;
        [NSLayoutConstraint activateConstraints:@[
            room, [note.leadingAnchor constraintEqualToAnchor:title.trailingAnchor constant:8],
            [note.firstBaselineAnchor constraintEqualToAnchor:title.firstBaselineAnchor],
            [note.trailingAnchor constraintLessThanOrEqualToAnchor:right.leadingAnchor constant:-12],
        ]];
    }
    return v;
}
@end
