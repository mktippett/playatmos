#import "VersionList.h"
#import "Tracks.h"

static const CGFloat kRow = 64, kWidth = 600;

@interface VersionList () <NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate>
@end

@implementation VersionList {
    Library *_library;
    LibraryAlbum *_viewed;
    NSArray<LibraryAlbum *> *_versions;
    NSImage *_Nullable (^_picture)(LibraryAlbum *);
    NSTableView *_table;
}

- (void)loadView {
    _table = [NSTableView new];
    NSTableColumn *c = [[NSTableColumn alloc] initWithIdentifier:@"version"];
    c.width = kWidth - 40;
    [_table addTableColumn:c];
    _table.columnAutoresizingStyle = NSTableViewUniformColumnAutoresizingStyle;
    _table.headerView = nil;
    _table.rowHeight = kRow;
    _table.selectionHighlightStyle = NSTableViewSelectionHighlightStyleNone;
    _table.backgroundColor = NSColor.clearColor;
    _table.dataSource = self;
    _table.delegate = self;
    _table.target = self;
    _table.action = @selector(clicked:);
    _table.menu = [NSMenu new];
    _table.menu.delegate = self;
    NSScrollView *s = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, kWidth, 100)];
    s.documentView = _table;
    s.hasVerticalScroller = YES;
    s.drawsBackground = NO;
    self.view = s;
}

- (void)showVersionsOf:(LibraryAlbum *)viewed in:(Library *)library picture:(NSImage *(^)(LibraryAlbum *))picture {
    _viewed = viewed; _library = library; _picture = picture;
    _versions = [library allVersionsOf:viewed];
    (void)self.view;
    self.preferredContentSize = NSMakeSize(kWidth, MIN(_versions.count, 6u) * (kRow + _table.intercellSpacing.height) + 20);
    [_table reloadData];
}

static NSTextField *line(NSString *s, NSFont *font, NSColor *color, NSLineBreakMode cut) {
    NSTextField *t = [NSTextField labelWithString:s];
    t.font = font;
    t.textColor = color;
    t.lineBreakMode = cut;
    [t setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    return t;
}
static NSString *facts(LibraryAlbum *a) {
    NSMutableArray *f = [NSMutableArray array];
    NSString *format = a.details ?: a.format;
    if (format) [f addObject:format];
    if (a.discs.count > 1) [f addObject:[NSString stringWithFormat:@"%lu discs", (unsigned long)a.discs.count]];
    if (a.tracks.count > 1) [f addObject:[NSString stringWithFormat:@"%lu tracks", (unsigned long)a.tracks.count]];
    [f addObject:trackClock(a.duration)];
    return [f componentsJoinedByString:@" · "];
}
- (BOOL)isPrimary:(LibraryAlbum *)a { return ![_library isTakenOut:a] && [_library versionsOf:a].count > 1 && a == [_library versionsOf:a][0]; }
- (NSString *)stateOf:(LibraryAlbum *)a {
    NSMutableArray *s = [NSMutableArray array];
    if (samePath(a.paths[0], _viewed.paths[0])) [s addObject:@"Viewing"];
    if ([self isPrimary:a]) [s addObject:@"✓ Primary"];
    if ([_library isTakenOut:a]) [s addObject:@"Not in the group"];
    if ([_library isOffline:a]) [s addObject:@"Offline"];
    return [s componentsJoinedByString:@" · "];
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)t { return (NSInteger)_versions.count; }
- (NSView *)tableView:(NSTableView *)t viewForTableColumn:(NSTableColumn *)c row:(NSInteger)r {
    LibraryAlbum *a = _versions[(NSUInteger)r];
    NSImageView *cover = [NSImageView new];
    cover.image = _picture(a) ?: [NSImage imageWithSystemSymbolName:@"music.note" accessibilityDescription:@"No cover"];
    cover.imageScaling = NSImageScaleProportionallyUpOrDown;
    // The folder tells versions of the same format apart; its end says more than its beginning.
    NSTextField *title = line(a.artist ? [NSString stringWithFormat:@"%@ · %@", a.title, a.artist] : a.title, [NSFont systemFontOfSize:13 weight:NSFontWeightMedium], NSColor.labelColor, NSLineBreakByTruncatingTail);
    NSTextField *what = line(facts(a), [NSFont systemFontOfSize:11], NSColor.labelColor, NSLineBreakByTruncatingTail);
    NSTextField *where = line(a.folder.lastPathComponent, [NSFont systemFontOfSize:11], NSColor.secondaryLabelColor, NSLineBreakByTruncatingMiddle);
    NSTextField *state = line([self stateOf:a], [NSFont systemFontOfSize:11], NSColor.secondaryLabelColor, NSLineBreakByTruncatingTail);
    // What one comes here for is a button of its own; the rest is behind the dots.
    const BOOL out = [_library isTakenOut:a], choice = !out && [_library versionsOf:a].count > 1 && ![self isPrimary:a];
    NSButton *act = [NSButton buttonWithTitle:out ? @"Return to Group" : @"Make Primary" target:self action:@selector(act:)];
    act.controlSize = NSControlSizeSmall;
    act.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    act.toolTip = out ? @"Show it as a version of the album again" : @"Show this version in the library";
    act.tag = r;
    act.hidden = !out && !choice;
    state.hidden = !state.stringValue.length;
    NSStackView *right = [NSStackView stackViewWithViews:@[state, act]];   // leaves no gap for what is hidden
    right.spacing = 10;
    for (NSView *x in @[state, act]) [x setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    [right setHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSButton *more = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"ellipsis.circle" accessibilityDescription:@"More"] target:self action:@selector(more:)];
    more.bordered = NO;
    more.toolTip = !out && [_library versionsOf:a].count > 1 ? @"Remove from Group, Show in Finder" : @"Show in Finder";
    more.tag = r;
    NSTableCellView *v = [NSTableCellView new];
    v.toolTip = a.paths[0];
    for (NSView *x in @[cover, title, what, where, right, more]) { x.translatesAutoresizingMaskIntoConstraints = NO; [v addSubview:x]; }
    [NSLayoutConstraint activateConstraints:@[
        [cover.leadingAnchor constraintEqualToAnchor:v.leadingAnchor constant:4], [cover.centerYAnchor constraintEqualToAnchor:v.centerYAnchor],
        [cover.widthAnchor constraintEqualToConstant:52], [cover.heightAnchor constraintEqualToConstant:52],
        [title.leadingAnchor constraintEqualToAnchor:cover.trailingAnchor constant:12], [title.topAnchor constraintEqualToAnchor:v.topAnchor constant:6],
        [what.leadingAnchor constraintEqualToAnchor:title.leadingAnchor], [what.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:2],
        [where.leadingAnchor constraintEqualToAnchor:title.leadingAnchor], [where.topAnchor constraintEqualToAnchor:what.bottomAnchor constant:2],
        [title.trailingAnchor constraintLessThanOrEqualToAnchor:right.leadingAnchor constant:-12],
        [what.trailingAnchor constraintLessThanOrEqualToAnchor:right.leadingAnchor constant:-12],
        [where.trailingAnchor constraintLessThanOrEqualToAnchor:right.leadingAnchor constant:-12],
        [right.trailingAnchor constraintEqualToAnchor:more.leadingAnchor constant:-10], [right.centerYAnchor constraintEqualToAnchor:v.centerYAnchor],
        [more.trailingAnchor constraintEqualToAnchor:v.trailingAnchor constant:-4], [more.centerYAnchor constraintEqualToAnchor:v.centerYAnchor],
    ]];
    return v;
}

- (void)clicked:(id)s {
    NSInteger r = _table.clickedRow;
    if (r >= 0 && r < (NSInteger)_versions.count && self.onShow) self.onShow(_versions[(NSUInteger)r]);
}
- (NSMenu *)menuFor:(NSInteger)row { return [self menuFor:row all:YES]; }
// all: also what has a button of its own.
- (NSMenu *)menuFor:(NSInteger)row all:(BOOL)all {
    LibraryAlbum *a = _versions[(NSUInteger)row];
    NSMenu *m = [NSMenu new];
    m.autoenablesItems = NO;
    void (^add)(NSString *, SEL, BOOL) = ^(NSString *title, SEL action, BOOL enabled) {
        NSMenuItem *it = [m addItemWithTitle:title action:action keyEquivalent:@""];
        it.target = self; it.representedObject = a; it.enabled = enabled;
    };
    if ([_library isTakenOut:a]) { if (all) add(@"Return to Group", @selector(putBack:), YES); }
    else if ([_library versionsOf:a].count > 1) {
        if (all) add(@"Make Primary", @selector(makePrimary:), ![self isPrimary:a]);
        add(@"Remove from Group", @selector(takeOut:), YES);
    }
    if (m.numberOfItems) [m addItem:[NSMenuItem separatorItem]];
    add(@"Show in Finder", @selector(finder:), YES);
    return m;
}
- (void)more:(NSButton *)b { [[self menuFor:b.tag all:NO] popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, NSMaxY(b.bounds) + 4) inView:b]; }
- (void)menuNeedsUpdate:(NSMenu *)m {   // a right click
    [m removeAllItems];
    m.autoenablesItems = NO;
    NSInteger r = _table.clickedRow;
    if (r < 0 || r >= (NSInteger)_versions.count) return;
    NSMenu *all = [self menuFor:r];
    for (NSMenuItem *it in all.itemArray) { [all removeItem:it]; [m addItem:it]; }
}
- (void)act:(NSButton *)b {
    LibraryAlbum *a = _versions[(NSUInteger)b.tag];
    if ([_library isTakenOut:a]) [_library putBack:a]; else [_library makePrimary:a];
}
- (void)makePrimary:(NSMenuItem *)s { [_library makePrimary:s.representedObject]; }
- (void)takeOut:(NSMenuItem *)s { [_library takeOut:s.representedObject]; }
- (void)putBack:(NSMenuItem *)s { [_library putBack:s.representedObject]; }
- (void)finder:(NSMenuItem *)s { if (self.onFinder) self.onFinder(s.representedObject); }

- (NSString *)summary {
    NSMutableArray *r = [NSMutableArray array];
    for (LibraryAlbum *a in _versions) [r addObject:[NSString stringWithFormat:@"%@ | %@ | %@", a.folder.lastPathComponent, facts(a), [self stateOf:a]]];
    return [r componentsJoinedByString:@"\n"];
}
@end
