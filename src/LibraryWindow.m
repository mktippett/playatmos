#import "LibraryWindow.h"
#import "AlbumPage.h"
#import "ProblemList.h"
#import "VersionList.h"

static const CGFloat kMargin = 24, kGap = 22, kMinCover = 160, kMinStill = 230, kMinPoster = 150, kTextHeight = 62;
static NSString *const kOrderKey = @"libraryOrder", *const kMovieOrderKey = @"moviesOrder", *const kDescendingKey = @"libraryDescending", *const kSectionKey = @"librarySection";
static NSUserInterfaceItemIdentifier const kItemID = @"album";

static NSString *plural(NSUInteger n, NSString *what) { return [NSString stringWithFormat:@"%lu %@%@", (unsigned long)n, what, n == 1 ? @"" : @"s"]; }
static NSString *lengthText(double s) {
    long m = lround(s / 60);
    return m >= 60 ? [NSString stringWithFormat:@"%ld h %ld min", m / 60, m % 60] : [NSString stringWithFormat:@"%ld min", m];
}

// ---------------------------------------------------------------------------
// A cover; with the mouse over it, buttons to play and to queue the album.
@interface CoverView : NSView
@property (nonatomic, nullable) NSImage *image;
@property (nonatomic) BOOL selected;
@property (nonatomic) BOOL film;          // which symbol stands in for a missing picture
@property (nonatomic) double watched;     // a bar along the bottom, 0: none
@property (copy) void (^onButton)(BOOL add);
@end
@implementation CoverView {
    NSImageView *_picture;
    NSView *_shade;
    NSView *_bar, *_barBack;
}
- (instancetype)initWithFrame:(NSRect)r {
    if (!(self = [super initWithFrame:r])) return nil;
    self.wantsLayer = YES;
    self.layer.cornerRadius = 6;
    self.layer.masksToBounds = YES;
    self.layer.borderColor = NSColor.controlAccentColor.CGColor;
    _picture = [[NSImageView alloc] initWithFrame:self.bounds];
    _picture.imageScaling = NSImageScaleProportionallyUpOrDown;
    _picture.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _picture.contentTintColor = [NSColor colorWithWhite:1 alpha:0.3];
    [_picture unregisterDraggedTypes];   // else it takes folders dropped on the window
    [self addSubview:_picture];
    // Views, not bare layers: those end up behind the picture.
    _barBack = [NSView new]; _bar = [NSView new];
    for (NSView *b in @[_barBack, _bar]) { b.wantsLayer = YES; b.hidden = YES; [self addSubview:b]; }
    _barBack.layer.backgroundColor = [NSColor colorWithWhite:0 alpha:0.6].CGColor;
    _bar.layer.backgroundColor = NSColor.controlAccentColor.CGColor;
    _shade = [[NSView alloc] initWithFrame:self.bounds];
    _shade.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _shade.wantsLayer = YES;
    _shade.layer.backgroundColor = [NSColor colorWithWhite:0 alpha:0.55].CGColor;
    _shade.hidden = YES;
    [self addSubview:_shade];
    NSStackView *row = [NSStackView stackViewWithViews:@[[self button:@"play.fill" size:34 tip:@"Play" action:@selector(play:)],
                                                         [self button:@"text.badge.plus" size:22 tip:@"Add to Queue" action:@selector(queue:)]]];
    row.spacing = 26;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [_shade addSubview:row];
    [row.centerXAnchor constraintEqualToAnchor:_shade.centerXAnchor].active = YES;
    [row.centerYAnchor constraintEqualToAnchor:_shade.centerYAnchor].active = YES;
    [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect options:NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect
                                                         owner:self userInfo:nil]];
    return self;
}
- (NSButton *)button:(NSString *)symbol size:(CGFloat)size tip:(NSString *)tip action:(SEL)action {
    NSImage *im = [[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:tip]
                   imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:size weight:NSFontWeightRegular]];
    NSButton *b = [NSButton buttonWithImage:im target:self action:action];
    b.bordered = NO;
    b.contentTintColor = NSColor.whiteColor;
    b.toolTip = tip;
    return b;
}
- (void)play:(id)s { if (self.onButton) self.onButton(NO); }
- (void)queue:(id)s { if (self.onButton) self.onButton(YES); }
- (void)setWatched:(double)w { _watched = MIN(MAX(w, 0), 1); self.needsLayout = YES; }
- (void)layout {
    [super layout];
    _bar.hidden = _barBack.hidden = _watched <= 0;
    _barBack.frame = NSMakeRect(0, 0, self.bounds.size.width, 5);
    _bar.frame = NSMakeRect(0, 0, round(self.bounds.size.width * _watched), 5);
}
- (void)mouseEntered:(NSEvent *)e { _shade.hidden = NO; }
- (void)mouseExited:(NSEvent *)e { _shade.hidden = YES; }
- (void)setSelected:(BOOL)s { _selected = s; self.layer.borderWidth = s ? 3 : 0; }
- (void)setImage:(NSImage *)im {
    _image = im;
    _shade.hidden = YES;   // the view may now show another album
    _picture.image = im ?: [[NSImage imageWithSystemSymbolName:_film ? @"film" : @"music.note" accessibilityDescription:@"No cover"]
                            imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:64 weight:NSFontWeightLight]];
    _picture.imageScaling = im ? NSImageScaleProportionallyUpOrDown : NSImageScaleNone;
    self.layer.backgroundColor = im && !_film ? NULL : [NSColor colorWithWhite:0.16 alpha:1].CGColor;
}
@end

// ---------------------------------------------------------------------------
// With the player in front, a click on a cover should do more than bring this window forward.
// (Not in the grid's own hitTest: it finds the item under the mouse with that.)
@interface CellView : NSView
@end
@implementation CellView
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (NSView *)hitTest:(NSPoint)p {
    NSView *v = [super hitTest:p];
    return !v || [v isKindOfClass:NSButton.class] ? v : self;
}
@end

@interface AlbumItem : NSCollectionViewItem
@property (readonly) CoverView *cover;
- (void)showAlbum:(LibraryAlbum *)a image:(nullable NSImage *)im playing:(BOOL)playing offline:(BOOL)offline shape:(CGFloat)shape film:(BOOL)film watched:(double)watched;
@property (copy) NSString *match;   // a third line: the track that was searched for
@end
@implementation AlbumItem {
    NSTextField *_title, *_sub, *_match;
    NSLayoutConstraint *_shape;   // height / width
}
- (void)loadView {
    NSView *v = [CellView new];
    _cover = [CoverView new];
    _title = [NSTextField wrappingLabelWithString:@""];
    _title.selectable = NO;
    _title.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
    _title.maximumNumberOfLines = 2;
    _title.cell.truncatesLastVisibleLine = YES;
    _sub = [NSTextField labelWithString:@""];
    _sub.font = [NSFont systemFontOfSize:12];
    _sub.textColor = NSColor.secondaryLabelColor;
    _sub.lineBreakMode = NSLineBreakByTruncatingTail;
    _match = [NSTextField labelWithString:@""];
    _match.font = [NSFont systemFontOfSize:12];
    _match.lineBreakMode = NSLineBreakByTruncatingTail;
    for (NSView *s in @[_cover, _title, _sub, _match]) {
        s.translatesAutoresizingMaskIntoConstraints = NO;
        [s setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
        [v addSubview:s];
        [s.leadingAnchor constraintEqualToAnchor:v.leadingAnchor].active = YES;
        [s.trailingAnchor constraintEqualToAnchor:v.trailingAnchor].active = YES;
    }
    [NSLayoutConstraint activateConstraints:@[
        [_cover.topAnchor constraintEqualToAnchor:v.topAnchor],
        [_title.topAnchor constraintEqualToAnchor:_cover.bottomAnchor constant:8],
        [_sub.topAnchor constraintEqualToAnchor:_title.bottomAnchor constant:2],
        [_match.topAnchor constraintEqualToAnchor:_sub.bottomAnchor constant:2],
    ]];
    _shape = [_cover.heightAnchor constraintEqualToAnchor:_cover.widthAnchor];
    _shape.active = YES;
    self.view = v;
}
- (void)showAlbum:(LibraryAlbum *)a image:(NSImage *)im playing:(BOOL)playing offline:(BOOL)offline shape:(CGFloat)shape film:(BOOL)film watched:(double)watched {
    if (_shape.multiplier != shape) {
        _shape.active = NO;
        _shape = [_cover.heightAnchor constraintEqualToAnchor:_cover.widthAnchor multiplier:shape];
        _shape.active = YES;
    }
    _cover.film = film;
    _cover.watched = watched;
    _cover.image = im;
    _title.stringValue = playing ? [@"▶ " stringByAppendingString:a.title] : a.title;
    _title.textColor = playing ? NSColor.controlAccentColor : NSColor.labelColor;
    NSMutableArray *sub = [NSMutableArray array];
    if (film && a.year) [sub addObject:a.year];   // an album's is in the tooltip and on its page
    if (a.artist) [sub addObject:a.artist];
    if (film) [sub addObject:lengthText(a.duration)];
    if (film && a.format) [sub addObject:a.format];
    _sub.stringValue = [sub componentsJoinedByString:@" · "];
    self.view.alphaValue = offline ? 0.4 : 1;
    if (!film && a.year) [sub addObject:a.year];
    NSMutableString *tip = [NSMutableString stringWithFormat:@"%@\n%@", a.title, [sub componentsJoinedByString:@" · "]];
    if (film) {
        if (watched > 0) [tip appendFormat:@"\n%@ left", lengthText(a.duration * (1 - watched))];
        [tip appendFormat:@"\n%@", a.paths[0].lastPathComponent];
    } else if (a.tracks.count) [tip appendFormat:@"\n%@ · %@", plural(a.tracks.count, @"track"), lengthText(a.duration)];
    else [tip appendFormat:@"\n%@", lengthText(a.duration)];
    if (a.paths.count > 1) [tip appendFormat:@" · %@", plural(a.paths.count, @"disc")];
    if (a.format && !film) [tip appendFormat:@"\n%@", a.format];
    if (offline) [tip appendString:@"\nIts folder can't be reached now."];
    self.view.toolTip = tip;
}
- (void)setSelected:(BOOL)s { super.selected = s; _cover.selected = s; }
- (NSString *)match { return _match.stringValue; }
- (void)setMatch:(NSString *)m { _match.stringValue = m; }
@end

// ---------------------------------------------------------------------------
@interface AlbumGrid : NSCollectionView
@property (copy) void (^onOpen)(NSIndexPath *, BOOL add);
@property (copy) void (^onClick)(NSIndexPath *);
@property (copy) NSMenu *(^menuFor)(NSIndexPath *);
@end
@implementation AlbumGrid
- (void)mouseDown:(NSEvent *)e {
    [super mouseDown:e];   // returns when the button is released
    NSIndexPath *p = [self indexPathForItemAtPoint:[self convertPoint:e.locationInWindow fromView:nil]];
    NSEventModifierFlags held = e.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagShift | NSEventModifierFlagControl | NSEventModifierFlagOption);
    if (e.clickCount == 1 && p && !held) self.onClick(p);
    if (e.clickCount == 2 && p) self.onOpen(p, (e.modifierFlags & NSEventModifierFlagOption) != 0);
}
- (void)keyDown:(NSEvent *)e {
    NSString *c = e.charactersIgnoringModifiers;
    NSIndexPath *p = self.selectionIndexPaths.anyObject;
    if (p && (e.modifierFlags & NSEventModifierFlagCommand) && [c characterAtIndex:0] == NSDownArrowFunctionKey) self.onClick(p);   // as in Finder
    else if (p && ([c isEqualToString:@"\r"] || [c isEqualToString:@"\x03"])) self.onOpen(p, (e.modifierFlags & NSEventModifierFlagOption) != 0);
    else if ([c isEqualToString:@" "]) [NSApp.mainMenu performKeyEquivalent:e];   // Play/Pause, which would not get it otherwise
    else [super keyDown:e];
}
- (NSMenu *)menuForEvent:(NSEvent *)e {
    NSIndexPath *p = [self indexPathForItemAtPoint:[self convertPoint:e.locationInWindow fromView:nil]];
    if (!p) return nil;
    self.selectionIndexPaths = [NSSet setWithObject:p];
    return self.menuFor(p);
}
@end

// Takes folders dropped anywhere on the window.
@interface LibraryRoot : NSView
@property (copy) void (^onFolders)(NSArray<NSURL *> *);
@end
@implementation LibraryRoot
static NSArray<NSURL *> *foldersIn(id<NSDraggingInfo> s) {
    NSMutableArray *r = [NSMutableArray array];
    for (NSURL *u in [s.draggingPasteboard readObjectsForClasses:@[NSURL.class] options:@{ NSPasteboardURLReadingFileURLsOnlyKey: @YES }])
        if (u.hasDirectoryPath) [r addObject:u];
    return r;
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)s { return foldersIn(s).count ? NSDragOperationCopy : NSDragOperationNone; }
- (BOOL)performDragOperation:(id<NSDraggingInfo>)s { self.onFolders(foldersIn(s)); return YES; }
@end

// ---------------------------------------------------------------------------
@interface LibraryWindow () <NSCollectionViewDataSource, NSCollectionViewDelegateFlowLayout, NSSearchFieldDelegate, NSMenuDelegate, NSPopoverDelegate>
@end

@implementation LibraryWindow {
    Library *_lib;               // the section shown, one of:
    Library *_music, *_movies;
    NSSegmentedControl *_section;
    NSUserDefaults *_prefs;
    NSArray<LibraryAlbum *> *_shown;
    AlbumGrid *_grid;
    NSScrollView *_scroll;
    NSSearchField *_search;
    NSButton *_problems;            // their number; opens the list
    NSPopover *_problemList, *_versionList, *_queueList;
    NSPopover *_closed;             // the one closed last,
    NSTimeInterval _closedAt, _pressedAt;   // when, and when the mouse was last pressed
    NSPopUpButton *_order, *_folders;
    LibraryOrder _by;
    NSMutableDictionary<NSString *, NSNumber *> *_descending;   // for each section and order the user changed
    NSTextField *_total, *_empty;
    NSButton *_emptyButton;
    NSCache<NSString *, NSImage *> *_images;
    CGFloat _laidOutWidth;
    NSLayoutConstraint *_barHeight;
    BOOL _showsMatches;          // some album was found by a track: room for its title
    BOOL _scanned;               // since the launch
    AlbumPage *_page;            // over the grid, hidden: none
    NSArray<NSString *> *_booklets;   // of the album on the page
    NSTimeInterval _pageOpened;  // by a click, which may be the first of two
    LibraryFilter *_filter;      // only these albums, nil: all
    NSButton *_filterButton;     // its name; a click shows all albums again
    NSButton *_back;             // to the page where the filter was clicked
    NSMutableArray<dispatch_block_t> *_backs;   // what the button does, the last one next
    dispatch_block_t _leave;     // the page was opened from the bar: what to do after closing it, to show what was there before
}

- (instancetype)initWithMusic:(Library *)music movies:(Library *)movies prefs:(NSUserDefaults *)prefs tokenFile:(NSString *)tokenFile {
    if (!(self = [super init])) return nil;
    _music = music; _movies = movies;
    movies.tokenFile = tokenFile;
    _lib = [prefs integerForKey:kSectionKey] == 1 ? movies : music;
    _prefs = prefs;
    _shown = @[];
    _images = [NSCache new];
    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 980, 680)
                                          styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable
                                            backing:NSBackingStoreBuffered defer:YES];
    _window.title = @"Library";
    _window.releasedWhenClosed = NO;
    _window.contentMinSize = NSMakeSize(700, 480);
    _window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];   // like the player
    _window.backgroundColor = [NSColor colorWithWhite:0.1 alpha:1];
    _window.titlebarAppearsTransparent = YES;
    [_window center];
    if (prefs == NSUserDefaults.standardUserDefaults) [_window setFrameAutosaveName:@"Library"];

    LibraryRoot *root = [[LibraryRoot alloc] initWithFrame:_window.contentView.bounds];
    [root registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    __weak LibraryWindow *ws = self;
    root.onFolders = ^(NSArray<NSURL *> *u) { [ws addFolders:u]; };

    _section = [NSSegmentedControl segmentedControlWithLabels:@[@"Music", @"Movies"] trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(sectionChanged:)];
    _section.selectedSegment = _lib == movies;
    _search = [NSSearchField new];
    _search.delegate = self;
    _order = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    _order.target = self;
    _order.action = @selector(orderChanged:);
    ((NSPopUpButtonCell *)_order.cell).altersStateOfSelectedItem = NO;   // two check marks: what by, and which way
    _descending = [([prefs dictionaryForKey:kDescendingKey] ?: @{}) mutableCopy];
    _backs = [NSMutableArray array];
    _back = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"chevron.left" accessibilityDescription:@"Back to the album"] target:self action:@selector(goBack:)];
    _back.toolTip = @"Back to the album (⌘[)";
    _back.keyEquivalent = @"[";
    _back.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    _filterButton = [NSButton buttonWithTitle:@"" image:[NSImage imageWithSystemSymbolName:@"xmark.circle.fill" accessibilityDescription:nil] target:self action:@selector(clearFilter:)];
    _filterButton.imagePosition = NSImageTrailing;
    _filterButton.lineBreakMode = NSLineBreakByTruncatingTail;
    for (NSButton *b in @[_back, _filterButton]) { b.refusesFirstResponder = YES; b.hidden = YES; }
    _folders = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:YES];
    [_folders addItemWithTitle:@"Folders"];
    _folders.menu.delegate = self;
    _total = [NSTextField labelWithString:@""];
    _total.textColor = NSColor.secondaryLabelColor;
    _total.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    _total.lineBreakMode = NSLineBreakByTruncatingTail;
    _total.alignment = NSTextAlignmentRight;
    _problems = [NSButton buttonWithTitle:@"" image:[NSImage imageWithSystemSymbolName:@"exclamationmark.triangle" accessibilityDescription:nil] target:self action:@selector(showProblems:)];
    _problems.bordered = NO;
    _problems.imagePosition = NSImageLeading;
    _problems.contentTintColor = NSColor.secondaryLabelColor;
    _problems.font = _total.font;
    _problems.toolTip = @"What could not be added, and why";
    _problems.refusesFirstResponder = YES;
    _problems.hidden = YES;
    NSStackView *counts = [NSStackView stackViewWithViews:@[_problems, _total]];   // leaves no gap for the button while it is hidden
    counts.spacing = 10;
    [_total setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];

    NSStackView *find = [NSStackView stackViewWithViews:@[_search, _back, _filterButton, _order]];   // leaves no gaps for what is hidden
    find.spacing = 12;
    [find setCustomSpacing:6 afterView:_back];
    [find setHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    // In a narrow window the counts give way first, then the search field, then the filter's name.
    NSLayoutConstraint *wide = [_search.widthAnchor constraintEqualToConstant:210];
    wide.priority = 470;
    [_filterButton setContentCompressionResistancePriority:480 forOrientation:NSLayoutConstraintOrientationHorizontal];

    for (NSView *v in @[_section, _back, _filterButton, _order, _folders]) [v setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];

    NSCollectionViewFlowLayout *fl = [NSCollectionViewFlowLayout new];
    fl.minimumInteritemSpacing = kGap;
    fl.minimumLineSpacing = kGap;
    fl.sectionInset = NSEdgeInsetsMake(8, kMargin, kMargin, kMargin);
    _grid = [[AlbumGrid alloc] initWithFrame:root.bounds];
    _grid.collectionViewLayout = fl;
    _grid.backgroundColors = @[NSColor.clearColor];
    _grid.selectable = YES;
    _grid.dataSource = self;
    _grid.delegate = self;
    [_grid registerClass:AlbumItem.class forItemWithIdentifier:kItemID];
    _grid.onOpen = ^(NSIndexPath *p, BOOL add) { [ws open:p add:add]; };
    _grid.menuFor = ^(NSIndexPath *p) { return [ws menuForAlbum:p]; };
    _scroll = [NSScrollView new];
    _scroll.drawsBackground = NO;
    _scroll.hasVerticalScroller = YES;
    _scroll.scrollerStyle = NSScrollerStyleOverlay;   // over the margin, so that the covers keep their width
    _scroll.documentView = _grid;
    _scroll.postsFrameChangedNotifications = YES;
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(resized:) name:NSViewFrameDidChangeNotification object:_scroll];

    _empty = [NSTextField wrappingLabelWithString:@""];
    _empty.alignment = NSTextAlignmentCenter;
    _empty.textColor = NSColor.secondaryLabelColor;
    _empty.font = [NSFont systemFontOfSize:15];
    _emptyButton = [NSButton buttonWithTitle:@"Add Folder…" target:self action:@selector(addFolder)];
    NSStackView *empty = [NSStackView stackViewWithViews:@[_empty, _emptyButton]];
    empty.orientation = NSUserInterfaceLayoutOrientationVertical;
    empty.spacing = 14;

    _grid.onClick = ^(NSIndexPath *p) { [ws showPage:p]; };
    _page = [AlbumPage new];
    _page.hidden = YES;
    _page.onBack = ^{ [ws leavePage]; };
    _page.onFilter = ^(LibraryFilter *f) { [ws showOnly:f]; };
    _page.onPlay = ^(BOOL add) { LibraryWindow *s = ws; if (s) [s openAlbum:s->_page.album add:add]; };
    _page.onMenu = ^NSMenu *{ LibraryWindow *s = ws; return s ? [s menuFor:s->_page.album onPage:YES] : nil; };
    _page.onBooklet = ^(NSView *b) { [ws showBooklets:b]; };
    _page.onTrack = ^(NSUInteger disc, NSUInteger track) { [ws playDisc:disc track:track]; };
    _page.onVersions = ^(NSView *b) { [ws showVersions:b]; };
    _playingTrack = NSNotFound;
    _bar = [PlayerBar new];
    _bar.hidden = YES;
    _bar.onQueue = ^(NSView *b) { [ws showQueue:b]; };
    _queueRows = @[];
    _barHeight = [_bar.heightAnchor constraintEqualToConstant:0];
    for (NSView *v in @[_bar, _scroll, _page, _section, find, counts, _folders, empty]) { v.translatesAutoresizingMaskIntoConstraints = NO; [root addSubview:v]; }
    [NSLayoutConstraint activateConstraints:@[
        [find.topAnchor constraintEqualToAnchor:root.topAnchor constant:10],
        [_section.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:kMargin],
        [_section.centerYAnchor constraintEqualToAnchor:find.centerYAnchor],
        [find.leadingAnchor constraintEqualToAnchor:_section.trailingAnchor constant:16],
        wide, [_search.widthAnchor constraintGreaterThanOrEqualToConstant:110], [_filterButton.widthAnchor constraintLessThanOrEqualToConstant:260], [_filterButton.widthAnchor constraintGreaterThanOrEqualToConstant:60],
        [counts.leadingAnchor constraintGreaterThanOrEqualToAnchor:find.trailingAnchor constant:12],
        [counts.trailingAnchor constraintEqualToAnchor:_folders.leadingAnchor constant:-12],
        [counts.centerYAnchor constraintEqualToAnchor:find.centerYAnchor],
        [_folders.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-kMargin],
        [_folders.centerYAnchor constraintEqualToAnchor:find.centerYAnchor],
        [_scroll.topAnchor constraintEqualToAnchor:find.bottomAnchor constant:12],
        [_scroll.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [_scroll.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [_scroll.bottomAnchor constraintEqualToAnchor:_bar.topAnchor],
        [_bar.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [_bar.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [_bar.bottomAnchor constraintEqualToAnchor:root.bottomAnchor],
        _barHeight,
        [_page.topAnchor constraintEqualToAnchor:_scroll.topAnchor], [_page.bottomAnchor constraintEqualToAnchor:_scroll.bottomAnchor],
        [_page.leadingAnchor constraintEqualToAnchor:root.leadingAnchor], [_page.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [empty.centerXAnchor constraintEqualToAnchor:root.centerXAnchor],
        [empty.centerYAnchor constraintEqualToAnchor:root.centerYAnchor],
        [_empty.widthAnchor constraintLessThanOrEqualToConstant:440],
    ]];
    _window.contentView = root;
    _window.initialFirstResponder = _grid;
    for (Library *l in @[music, movies]) { __weak Library *wl = l; l.onChange = ^{ LibraryWindow *s = ws; if (s && s->_lib == wl) [s refresh]; }; }
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(refresh) name:NSWindowDidBecomeKeyNotification object:_window];   // how far films were watched
    [self fillOrder];
    // The arrows are menu shortcuts (skip 10 s), and menus come first: hand them to the grid and the search field here.
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *e) {
        LibraryWindow *s = ws;
        if (s && !s->_page.hidden && e.window == s->_window && ![s->_window.firstResponder isKindOfClass:NSText.class] &&
            (e.keyCode == 53 || (e.keyCode == 126 && e.modifierFlags & NSEventModifierFlagCommand))) { [s leavePage]; return nil; }   // Esc, ⌘↑
        unichar c = e.charactersIgnoringModifiers.length ? [e.charactersIgnoringModifiers characterAtIndex:0] : 0;
        BOOL arrow = c >= NSUpArrowFunctionKey && c <= NSRightArrowFunctionKey && !(e.modifierFlags & NSEventModifierFlagCommand);
        if (!s || e.window != s->_window) return e;
        NSResponder *r = s->_window.firstResponder;
        if (e.keyCode == 53 && r == s->_grid && s->_search.stringValue.length) { [s clearSearch]; return nil; }
        if (e.keyCode == 53 && r == s->_grid && s->_filter) { [s clearFilter:nil]; return nil; }
        if (!arrow || (r != s->_grid && ![r isKindOfClass:NSText.class])) return e;   // NSText: the search field
        [r keyDown:e];
        return nil;
    }];
    // A click opens the album's page at once; if it was the first of a double click, the second one plays the album.
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown handler:^NSEvent *(NSEvent *e) {
        LibraryWindow *s = ws;
        if (s) s->_pressedAt = e.timestamp;
        if (!s || e.window != s->_window || s->_page.hidden || e.clickCount != 2 || e.timestamp - s->_pageOpened > NSEvent.doubleClickInterval) return e;
        s->_pageOpened = 0;
        [s openAlbum:s->_page.album add:NO];
        return nil;
    }];
    [self refresh];
    return self;
}

- (void)show {
    [_window makeKeyAndOrderFront:nil];
    // Once per launch, both sections; after that only "Look for Changes" (and adding or removing a folder).
    if (_scanned) return;
    _scanned = YES;
    [_music scan];
    [_movies scan];
}

- (LibraryAlbum *)filmAt:(NSString *)path {
    for (LibraryAlbum *a in _movies.albums) if (samePath(a.paths[0], path)) return a;
    return nil;
}
- (BOOL)hasFolders { return _music.roots.count || _movies.roots.count; }
- (void)setBarShown:(BOOL)b { _barShown = b; _bar.hidden = !b; _barHeight.constant = b ? 76 : 0; if (!b) [_queueList close]; }
- (BOOL)films { return _lib == _movies; }
/// Height / width of the pictures: posters are upright, stills wide.
- (CGFloat)shape { return ![self films] ? 1 : _lib.findsPosters ? 1.5 : 9.0 / 16; }
static const NSInteger kAscending = 100;   // tags of the last two entries: this and the next
- (NSString *)directionKey { return [NSString stringWithFormat:@"%@%ld", [self films] ? @"movies" : @"music", (long)_by]; }
- (BOOL)isDescending { return (_descending[[self directionKey]] ?: @(_by == LibraryByDate)).boolValue; }   // the newest first, unless changed
- (void)checkOrder {
    [_order selectItemWithTag:_by];   // the button's title
    for (NSMenuItem *it in _order.itemArray) it.state = !it.separatorItem && (it.tag == _by || it.tag == kAscending + [self isDescending]);
}
- (void)fillOrder {
    NSArray *names = [self films] ? @[@"By Title", @"By Year", @"By Date"] : @[@"By Artist", @"By Album", @"By Year", @"By Date"];
    NSArray *orders = [self films] ? @[@(LibraryByTitle), @(LibraryByYear), @(LibraryByDate)] : @[@(LibraryByArtist), @(LibraryByTitle), @(LibraryByYear), @(LibraryByDate)];
    [_order removeAllItems];
    [_order addItemsWithTitles:names];
    for (NSUInteger i = 0; i < names.count; i++) [_order itemAtIndex:(NSInteger)i].tag = [orders[i] integerValue];
    [_order.menu itemWithTag:LibraryByDate].toolTip = @"When the files were last changed";
    [_order.menu addItem:[NSMenuItem separatorItem]];
    for (int d = 0; d < 2; d++) {
        [_order addItemWithTitle:d ? @"Descending" : @"Ascending"];
        _order.lastItem.tag = kAscending + d;
    }
    _by = [_prefs integerForKey:[self films] ? kMovieOrderKey : kOrderKey];
    if (![orders containsObject:@(_by)]) _by = [orders[0] integerValue];
    [self checkOrder];
    _search.placeholderString = [self films] ? @"Title, year or Atmos" : @"Album, artist, composer, track or year";
}
- (void)sectionChanged:(id)s {
    [self closePage];
    [self forgetFilter];
    _lib = _section.selectedSegment == 1 ? _movies : _music;
    [_prefs setInteger:_section.selectedSegment forKey:kSectionKey];
    _search.stringValue = @"";
    _grid.selectionIndexPaths = [NSSet set];
    [self fillOrder];
    [self refresh];
    [_grid.collectionViewLayout invalidateLayout];
    [_grid scrollPoint:NSZeroPoint];
    [_window makeFirstResponder:_grid];
}
- (void)refresh {
    NSString *sel = [self albumAt:_grid.selectionIndexPaths.anyObject].paths[0];
    _shown = [_lib albumsMatching:_search.stringValue within:_filter order:_by descending:[self isDescending]];
    BOOL matches = NO;
    for (LibraryAlbum *a in _shown) if ((matches = [a tracksMatching:_search.stringValue].count > 0)) break;
    if (matches != _showsMatches) { _showsMatches = matches; [_grid.collectionViewLayout invalidateLayout]; }
    [_grid reloadData];
    for (NSUInteger i = 0; sel && i < _shown.count; i++)
        if ([self isPath:sel in:_shown[i]]) _grid.selectionIndexPaths = [NSSet setWithObject:[NSIndexPath indexPathForItem:(NSInteger)i inSection:0]];

    NSUInteger tracks = 0; double secs = 0;
    for (LibraryAlbum *a in _shown) { tracks += MAX(a.tracks.count, 1u); secs += a.duration; }
    NSMutableArray *t = [NSMutableArray array];
    if (_shown.count) [t addObjectsFromArray:[self films] ? @[plural(_shown.count, @"film"), lengthText(secs)] : @[plural(_shown.count, @"album"), plural(tracks, @"track"), lengthText(secs)]];
    // First, since a narrow window cuts off the end.
    if (_lib.scanning) [t insertObject:[self films] ? @"looking for films…" : @"looking for albums…" atIndex:0];
    _total.stringValue = [t componentsJoinedByString:@" · "];
    _total.toolTip = _total.stringValue;
    _problems.hidden = _lib.scanning || !_lib.problems.count || _filter;   // they are the whole library's, and the filter needs the room
    _problems.title = plural(_lib.problems.count, @"problem");
    if (_problems.hidden) [_problemList close];

    NSString *e = @"";
    if (!_lib.roots.count) e = [self films] ? @"Add the folder that holds your films, or drop it here." : @"Add the folder that holds your albums (WavPack, FLAC, WAV, DSF or SACD images), or drop it here.";
    else if (!_shown.count && _lib.albums.count) e = [self films] ? @"No film matches." : @"No album matches.";
    else if (!_shown.count && !_lib.scanning) e = [self allOffline] ? @"The library's folders can't be reached now." : [self films] ? @"No films in the library's folders." : @"No albums in the library's folders.";
    _empty.stringValue = e;
    _empty.hidden = !e.length;
    _emptyButton.hidden = _lib.roots.count > 0;
    [self updatePage];
}

static NSMenuItem *entry(NSMenu *m, NSString *title, id target, SEL action, id object);
// --- Booklets: looked for when a page or an album's menu is opened, in the background since a share may be slow ---
static void findBooklets(LibraryAlbum *a, void (^then)(NSArray<NSString *> *)) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<NSString *> *found = bookletsOf(a);
        dispatch_async(dispatch_get_main_queue(), ^{ then(found); });
    });
}
- (void)openBooklet:(NSMenuItem *)s {
    [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:s.representedObject] configuration:[NSWorkspaceOpenConfiguration configuration] completionHandler:^(NSRunningApplication *app, NSError *e) {
        if (e) NSLog(@"PlayAtmos: the booklet could not be opened: %@", e.localizedDescription);
    }];
}
// One: "Booklet"; several: their names, with the disc's folder.
- (NSArray<NSMenuItem *> *)bookletItems:(NSArray<NSString *> *)paths of:(LibraryAlbum *)a {
    NSMenu *m = [NSMenu new];
    for (NSString *p in paths) {
        NSString *dir = p.stringByDeletingLastPathComponent, *name = p.lastPathComponent.stringByDeletingPathExtension;
        if (![dir isEqualToString:a.folder]) name = [NSString stringWithFormat:@"%@ – %@", dir.lastPathComponent, name];
        entry(m, paths.count > 1 ? name : @"Open Booklet", self, @selector(openBooklet:), p);
    }
    NSArray *r = m.itemArray;
    [m removeAllItems];
    return r;
}
- (void)showBooklets:(NSView *)button {
    LibraryAlbum *a = _page.album;
    if (!a || !_booklets.count) return;
    NSArray<NSMenuItem *> *items = [self bookletItems:_booklets of:a];
    if (items.count == 1) { [self openBooklet:items[0]]; return; }
    NSMenu *m = [NSMenu new];
    for (NSMenuItem *i in items) [m addItem:i];
    [m popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, button.flipped ? NSMaxY(button.bounds) + 4 : -4) inView:button];
}

// --- The page of one album ---
- (void)showPage:(NSIndexPath *)p { [self showPageOf:[self albumAt:p]]; }
- (void)showPageOf:(nullable LibraryAlbum *)a {
    if (!a || [self films]) return;
    if (![a.paths[0] isEqualToString:_page.album.paths[0]]) { _booklets = nil; _page.hasBooklet = NO; }
    [self fillPage:a];
    __weak LibraryWindow *ws = self;
    findBooklets(a, ^(NSArray<NSString *> *found) {
        LibraryWindow *s = ws;
        if (!s || ![s->_page.album.paths[0] isEqualToString:a.paths[0]]) return;   // another page by now
        s->_booklets = found;
        s->_page.hasBooklet = found.count > 0;
    });
    [_page selectFirstFound];
    _page.hidden = NO;
    _scroll.hidden = YES;
    [self updateFilter];
    _pageOpened = NSProcessInfo.processInfo.systemUptime;
    [_window makeFirstResponder:_page.keyView];
}
- (void)closePage {
    if (_page.hidden) return;
    [_versionList close];
    [self setLeave:nil title:nil];
    _page.hidden = YES;
    _scroll.hidden = NO;
    [self updateFilter];
    if (![_window.firstResponder isKindOfClass:NSText.class]) [_window makeFirstResponder:_grid];   // not while typing
}
- (void)setLeave:(nullable dispatch_block_t)b title:(nullable NSString *)title { _leave = b; _page.backTitle = title; }
- (void)leavePage {
    dispatch_block_t then = _leave;
    [self closePage];
    if (then) then();
}

// --- The playing album's page, from the bar ---
- (nullable LibraryAlbum *)playingAlbum {
    if (_playingPath) for (LibraryAlbum *a in _music.albums) for (NSString *p in a.paths) if (samePath(p, _playingPath)) return a;
    return nil;
}
- (BOOL)playingHasPage { return [self playingAlbum] != nil; }
- (BOOL)togglePlayingPage {
    LibraryAlbum *a = [self playingAlbum];
    if (!a) return NO;
    if (!_page.hidden && samePath(_page.album.paths[0], a.paths[0])) {
        [self leavePage];
        return YES;
    }
    __weak LibraryWindow *ws = self;
    dispatch_block_t back = ^{};   // the grid lies under the page as it was
    NSString *title = nil;
    if ([self films]) {
        NSString *search = _search.stringValue;
        NSPoint at = _scroll.contentView.bounds.origin;
        title = @"Movies";
        back = ^{ [ws showMovies:search at:at]; };
        _section.selectedSegment = 0;
        [self sectionChanged:nil];
    } else if (!_page.hidden) {
        NSString *path = _page.album.paths[0], *beforeTitle = _leave ? _page.backTitle : nil;
        NSPoint at = _page.keyView.enclosingScrollView.contentView.bounds.origin;
        dispatch_block_t before = _leave;
        title = @"Back";
        back = ^{ [ws reopen:path at:at leave:before title:beforeTitle]; };
    }
    [self showPageOf:a];
    [self setLeave:back title:title];
    _pageOpened = 0;   // a double click plays only what was clicked in the grid
    [_window.contentView layoutSubtreeIfNeeded];
    [_page scrollToPlaying];
    return YES;
}
- (void)showMovies:(NSString *)search at:(NSPoint)at {
    _section.selectedSegment = 1;
    [self sectionChanged:nil];
    _search.stringValue = search;
    [self refresh];
    [_window.contentView layoutSubtreeIfNeeded];
    [_grid scrollPoint:at];
}
- (void)reopen:(NSString *)path at:(NSPoint)at leave:(nullable dispatch_block_t)leave title:(nullable NSString *)title {
    for (LibraryAlbum *a in _lib.albums) if ([a.paths[0] isEqualToString:path]) {
        [self showPageOf:a];
        [self setLeave:leave title:title];
        [_window.contentView layoutSubtreeIfNeeded];
        [_page.keyView scrollPoint:at];
        break;
    }
    _pageOpened = 0;
}

// --- The queue, from the bar ---
- (void)setQueueRows:(NSArray<ListRow *> *)rows {
    _queueRows = [rows copy];
    if (_queueList.shown) [self fillQueue];
}
- (void)fillQueue {
    TrackListView *l = (TrackListView *)_queueList.contentViewController.view;
    l.rows = _queueRows;
    _queueList.contentSize = NSMakeSize(440, MIN(l.naturalHeight, 380));
}
- (void)showQueue:(NSView *)button {
    if (_queueList.shown) { [_queueList close]; _closed = nil; return; }
    if ([self justClosed:_queueList]) return;
    __weak LibraryWindow *ws = self;
    TrackListView *l = [[TrackListView alloc] initWithFrame:NSMakeRect(0, 0, 440, 200)];
    l.layer.backgroundColor = nil;   // the popover has its own
    l.playsOnClick = YES;
    l.onPlay = ^(ListRow *r) { LibraryWindow *s = ws; if (s.onQueueRow) s.onQueueRow(r); };
    l.onClear = ^{ LibraryWindow *s = ws; if (s.onClearQueue) s.onClearQueue(); };
    NSViewController *c = [NSViewController new];
    c.view = l;
    _queueList = [NSPopover new];
    _queueList.delegate = self;
    _queueList.behavior = NSPopoverBehaviorTransient;
    _queueList.contentViewController = c;
    [self fillQueue];
    [_queueList showRelativeToRect:button.bounds ofView:button preferredEdge:NSRectEdgeMaxY];
}
- (void)fillPage:(LibraryAlbum *)a {
    NSUInteger n = [_lib versionsOf:a].count;
    _page.versions = n > 1 ? plural(n, @"Version") : [_lib allVersionsOf:a].count > 1 ? @"Versions" : nil;   // the latter: some were taken out
    _page.search = _search.stringValue;
    _page.marked = [_lib tracksOf:a by:_filter];
    Library *lib = _lib;
    [_page showAlbum:a artists:[_lib artistsOf:a] year:[_lib yearOf:a] labels:[_lib labelsOf:a] composers:^(NSString *tag) { return [lib composersIn:tag]; } cover:[self pictureOf:a] playing:_playingPath track:_playingTrack];
    if (!_versionList.shown) return;
    if (_page.versions) [self fillVersions:(VersionList *)_versionList.contentViewController]; else [_versionList close];
}
- (void)fillVersions:(VersionList *)l {
    __weak LibraryWindow *ws = self;
    [l showVersionsOf:_page.album in:_lib picture:^NSImage *(LibraryAlbum *a) { return [ws pictureOf:a]; }];
}
// A press outside a popover closes it. If that was on the button that opened it, the click must not open it again.
- (void)popoverWillClose:(NSNotification *)n { _closed = n.object; _closedAt = NSProcessInfo.processInfo.systemUptime; }
- (BOOL)justClosed:(nullable NSPopover *)p {
    BOOL yes = p && _closed == p && _closedAt >= _pressedAt - 0.05 && NSApp.currentEvent.type == NSEventTypeLeftMouseUp;
    _closed = nil;
    return yes;
}
- (void)showVersions:(NSView *)button {
    if (_versionList.shown) { [_versionList close]; _closed = nil; return; }
    if ([self justClosed:_versionList]) return;
    VersionList *l = [VersionList new];
    __weak LibraryWindow *ws = self;
    l.onFinder = ^(LibraryAlbum *a) { [ws reveal:a]; };
    l.onShow = ^(LibraryAlbum *a) {
        LibraryWindow *s = ws;
        if (!s) return;
        [s->_versionList close];
        [s showPageOf:a];
        s->_pageOpened = 0;   // a double click plays only what was clicked in the grid
    };
    [self fillVersions:l];
    _versionList = [NSPopover new];
    _versionList.delegate = self;
    _versionList.behavior = NSPopoverBehaviorTransient;
    _versionList.contentViewController = l;
    [_versionList showRelativeToRect:button.bounds ofView:button preferredEdge:NSRectEdgeMinY];
}

// --- Only the albums of one artist, composer, year or label ---
- (void)updateFilter {
    _filterButton.hidden = !_filter;
    _filterButton.title = _filter.name ?: @"";
    _filterButton.toolTip = _filter ? [NSString stringWithFormat:@"Only %@. Click to see all again (Esc)", _filter.albums] : nil;
    _back.hidden = !_backs.count || !_page.hidden;   // the page has a button of its own
}
- (void)forgetFilter { _filter = nil; [_backs removeAllObjects]; [self updateFilter]; }
- (void)showOnly:(LibraryFilter *)f {
    NSString *path = _page.album.paths[0], *search = _search.stringValue;
    LibraryFilter *before = _filter;
    dispatch_block_t leave = _leave;
    NSString *title = leave ? _page.backTitle : nil;
    __weak LibraryWindow *ws = self;
    [_backs addObject:^{ LibraryWindow *s = ws; [s restore:before search:search page:path]; if (s && !s->_page.hidden) [s setLeave:leave title:title]; }];
    _filter = f;
    _search.stringValue = @"";
    [self showGrid];
}
- (void)restore:(nullable LibraryFilter *)f search:(NSString *)search page:(NSString *)path {
    _filter = f;
    _search.stringValue = search;
    [self showGrid];
    for (LibraryAlbum *a in _lib.albums) if ([a.paths[0] isEqualToString:path]) { [self showPageOf:a]; break; }
    _pageOpened = 0;   // the second click of a double one on Back must not play the album
}
- (void)goBack:(id)s {
    dispatch_block_t back = _backs.lastObject;
    if (!back) return;
    [_backs removeLastObject];
    back();
}
- (void)clearFilter:(id)s {
    [self forgetFilter];
    [self showGrid];
}
- (void)showGrid {
    BOOL typing = _page.hidden && [_window.firstResponder isKindOfClass:NSText.class];
    [self closePage];
    if (!typing) [_window makeFirstResponder:_grid];
    [self updateFilter];
    [self refresh];
    [_grid scrollPoint:NSZeroPoint];
}

// After a scan the album may have changed, or be gone.
- (void)updatePage {
    if (_page.hidden) return;
    for (LibraryAlbum *a in _lib.albums) if ([a.paths[0] isEqualToString:_page.album.paths[0]]) { [self fillPage:a]; return; }
    [self closePage];
}
- (void)playDisc:(NSUInteger)disc track:(NSUInteger)track {
    NSArray<NSString *> *paths = _page.album.paths;
    NSMutableArray *u = [NSMutableArray array];
    for (NSUInteger i = disc; i < paths.count; i++) [u addObject:[NSURL fileURLWithPath:paths[i]]];
    if (u.count && self.onPlayTrack) self.onPlayTrack(u, track);
}
- (void)setPlayingTrack:(NSUInteger)k {
    if (k == _playingTrack) return;
    _playingTrack = k;
    [self updatePage];
}
- (BOOL)allOffline {
    for (NSString *r in _lib.roots) if (![_lib isRootOffline:r]) return NO;
    return YES;
}
- (void)setPlayingPath:(NSString *)p {
    if (p == _playingPath || [p isEqualToString:_playingPath]) return;
    _playingPath = [p copy];
    [self refresh];
}

// --- Actions ---
- (void)controlTextDidChange:(NSNotification *)n { [self closePage]; [self refresh]; [_grid scrollPoint:NSZeroPoint]; }
- (void)find {
    [_window makeKeyAndOrderFront:nil];
    [_window makeFirstResponder:_search];   // selects what is in it
}
- (void)clearSearch { _search.stringValue = @""; [self controlTextDidChange:[NSNotification notificationWithName:NSControlTextDidChangeNotification object:_search]]; }
- (void)leaveSearch {
    if (!_page.hidden) { [_window makeFirstResponder:_page.keyView]; return; }
    [_window makeFirstResponder:_grid];
    if (!_shown.count) return;
    if (!_grid.selectionIndexPaths.count) _grid.selectionIndexPaths = [NSSet setWithObject:[NSIndexPath indexPathForItem:0 inSection:0]];
    [_grid scrollToItemsAtIndexPaths:_grid.selectionIndexPaths scrollPosition:NSCollectionViewScrollPositionNearestHorizontalEdge];
}
// ↓ and Return go on to the albums. Esc empties the field, then shows all albums again, then leaves the field.
- (BOOL)control:(NSControl *)c textView:(NSTextView *)v doCommandBySelector:(SEL)s {
    if (s == @selector(cancelOperation:) && _search.stringValue.length) { [self clearSearch]; return YES; }
    if (s == @selector(cancelOperation:) && _filter && _page.hidden) { [self clearFilter:nil]; return YES; }
    if (s != @selector(moveDown:) && s != @selector(insertNewline:) && s != @selector(cancelOperation:)) return NO;
    if (s == @selector(cancelOperation:) || _shown.count) [self leaveSearch];
    return YES;
}
- (void)orderChanged:(id)s {
    [self closePage];
    NSInteger tag = _order.selectedTag;
    if (tag >= kAscending) {
        _descending[[self directionKey]] = @(tag > kAscending);
        [_prefs setObject:_descending forKey:kDescendingKey];
    } else {
        _by = tag;
        [_prefs setInteger:tag forKey:[self films] ? kMovieOrderKey : kOrderKey];
    }
    [self checkOrder];
    [self refresh];
    [_grid scrollPoint:NSZeroPoint];
}
- (void)addFolder {
    NSOpenPanel *p = [NSOpenPanel openPanel];
    p.canChooseFiles = NO;
    p.canChooseDirectories = YES;
    p.allowsMultipleSelection = YES;
    p.message = [self films] ? @"Choose folders with films. Folders inside them are searched too; nothing in them is changed." : @"Choose folders with albums (WavPack, FLAC, WAV, DSF or SACD images). Folders inside them are searched too; nothing in them is changed.";
    p.prompt = @"Add to Library";
    if ([p runModal] == NSModalResponseOK) [self addFolders:p.URLs];
}
- (void)addFolders:(NSArray<NSURL *> *)urls {
    BOOL any = NO;
    for (NSURL *u in urls) any |= [_lib addRoot:u.path];
    if (!any && urls.count) [_lib scan];   // there already: at least look for what is new in it
}
static void showFile(NSString *path) { [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[[NSURL fileURLWithPath:path]]]; }
- (void)showProblems:(id)s {
    if (_problemList.shown) { [_problemList close]; _closed = nil; return; }
    if ([self justClosed:_problemList]) return;
    ProblemList *l = [[ProblemList alloc] initWithProblems:_lib.problems];
    l.onFinder = ^(NSString *p) { showFile(p); };
    _problemList = [NSPopover new];
    _problemList.delegate = self;
    _problemList.behavior = NSPopoverBehaviorTransient;
    _problemList.contentViewController = l;
    [_problemList showRelativeToRect:_problems.bounds ofView:_problems preferredEdge:NSRectEdgeMinY];
}
- (void)rescan:(id)s { [_lib scan]; }
- (void)removeFolder:(NSMenuItem *)s { [_lib removeRoot:s.representedObject]; }
- (void)showInFinder:(NSMenuItem *)s { showFile(s.representedObject); }
- (void)reveal:(nullable LibraryAlbum *)a { if (a) showFile(a.paths.count > 1 ? a.folder : a.paths[0]); }
- (nullable LibraryAlbum *)current { return _page.hidden ? [self albumAt:_grid.selectionIndexPaths.anyObject] : _page.album; }
- (BOOL)hasCurrent { return [self current] != nil; }
- (void)revealCurrent { [self reveal:[self current]]; }
- (void)revealItem:(NSMenuItem *)s { [self reveal:s.representedObject]; }
- (void)pageItem:(NSMenuItem *)s { [self showPageOf:s.representedObject]; }

- (nullable LibraryAlbum *)albumAt:(nullable NSIndexPath *)p { return p && p.item < (NSInteger)_shown.count ? _shown[(NSUInteger)p.item] : nil; }
- (void)open:(NSIndexPath *)p add:(BOOL)add { [self openAlbum:[self albumAt:p] add:add]; }
- (void)openAlbum:(nullable LibraryAlbum *)a add:(BOOL)add {
    NSMutableArray *u = [NSMutableArray array];
    for (NSString *p in a.paths) [u addObject:[NSURL fileURLWithPath:p]];
    if (u.count && self.onPlay) self.onPlay(u, add, [self films]);
}
- (void)playItem:(NSMenuItem *)s { [self openAlbum:s.representedObject add:NO]; }
- (void)queueItem:(NSMenuItem *)s { [self openAlbum:s.representedObject add:YES]; }

static NSMenuItem *entry(NSMenu *m, NSString *title, id target, SEL action, id object) {
    NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:@""];
    it.target = target;
    it.representedObject = object;
    [m addItem:it];
    return it;
}
- (NSMenu *)menuForAlbum:(NSIndexPath *)p { return [self menuFor:[self albumAt:p] onPage:NO]; }
- (NSMenu *)menuFor:(nullable LibraryAlbum *)a onPage:(BOOL)page {
    NSMenu *m = [NSMenu new];
    if (!page && ![self films]) entry(m, @"Show Tracks", self, @selector(pageItem:), a);
    entry(m, @"Play", self, @selector(playItem:), a);
    entry(m, @"Add to Queue", self, @selector(queueItem:), a);
    [m addItem:[NSMenuItem separatorItem]];
    entry(m, @"Show in Finder", self, @selector(revealItem:), a);
    if (!a || [self films]) return m;
    __weak LibraryWindow *ws = self;
    findBooklets(a, ^(NSArray<NSString *> *found) {   // added to the open menu
        NSArray<NSMenuItem *> *items = [ws bookletItems:found of:a];
        if (items.count < 2) { if (items.count) [m addItem:items[0]]; return; }
        NSMenu *sub = [NSMenu new];
        for (NSMenuItem *i in items) [sub addItem:i];
        entry(m, @"Open Booklet", nil, NULL, nil).submenu = sub;
    });
    return m;
}
// The Folders button.
- (void)menuNeedsUpdate:(NSMenu *)m {
    while (m.numberOfItems > 1) [m removeItemAtIndex:1];   // the first is the button's title
    entry(m, @"Add Folder…", self, @selector(addFolder), nil);
    entry(m, @"Look for Changes", self, _lib.roots.count ? @selector(rescan:) : NULL, nil);
    if (_lib.roots.count) [m addItem:[NSMenuItem separatorItem]];
    for (NSString *r in _lib.roots) {
        NSMenuItem *it = entry(m, [_lib isRootOffline:r] ? [r stringByAppendingString:@"  (can't be reached)"] : r, nil, NULL, nil);
        NSMenu *sub = [NSMenu new];
        entry(sub, @"Show in Finder", self, @selector(showInFinder:), r);
        entry(sub, @"Remove from Library", self, @selector(removeFolder:), r).toolTip = @"The files stay where they are";
        it.submenu = sub;
    }
}

// Of this album or another version of it.
- (BOOL)isPath:(nullable NSString *)path in:(LibraryAlbum *)a {
    for (LibraryAlbum *v in [_lib versionsOf:a]) for (NSString *p in v.paths) if (samePath(p, path)) return YES;
    return NO;
}
- (nullable NSImage *)pictureOf:(LibraryAlbum *)a {
    NSString *file = a.poster ?: a.thumb;
    NSImage *im = file ? [_images objectForKey:file] : nil;
    if (!im && file && (im = [[NSImage alloc] initWithContentsOfFile:file])) [_images setObject:im forKey:file];
    return im;
}

// --- Grid ---
- (NSInteger)collectionView:(NSCollectionView *)v numberOfItemsInSection:(NSInteger)s { return (NSInteger)_shown.count; }
- (NSCollectionViewItem *)collectionView:(NSCollectionView *)v itemForRepresentedObjectAtIndexPath:(NSIndexPath *)p {
    AlbumItem *it = [v makeItemWithIdentifier:kItemID forIndexPath:p];
    LibraryAlbum *a = [self albumAt:p];
    [it showAlbum:a image:[self pictureOf:a] playing:[self isPath:_playingPath in:a] offline:[_lib isOffline:a]
              shape:[self shape] film:[self films] watched:[self films] && self.watched ? self.watched(a.paths[0]) : 0];
    NSUInteger versions = [_lib versionsOf:a].count;
    if (versions > 1) it.view.toolTip = [it.view.toolTip stringByAppendingFormat:@"\n%@", plural(versions, @"version")];
    NSString *match = [a matchFor:_search.stringValue];
    it.match = match ? [@"♪ " stringByAppendingString:match] : @"";
    __weak LibraryWindow *ws = self;
    it.cover.onButton = ^(BOOL add) { [ws openAlbum:a add:add]; };
    return it;
}
// As many columns as fit; the covers grow to fill the width.
- (NSSize)collectionView:(NSCollectionView *)v layout:(NSCollectionViewLayout *)l sizeForItemAtIndexPath:(NSIndexPath *)p {
    CGFloat w = _scroll.contentSize.width - 2 * kMargin;
    CGFloat n = MAX(1, floor((w + kGap) / (([self shape] > 1 ? kMinPoster : [self films] ? kMinStill : kMinCover) + kGap)));
    CGFloat side = floor((w - (n - 1) * kGap) / n);
    return NSMakeSize(side, round(side * [self shape]) + kTextHeight + (_showsMatches ? 17 : 0));
}
- (void)resized:(NSNotification *)n {
    if (_scroll.contentSize.width == _laidOutWidth) return;
    _laidOutWidth = _scroll.contentSize.width;
    [_grid.collectionViewLayout invalidateLayout];
}
@end
