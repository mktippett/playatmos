#import "ProblemList.h"

static const CGFloat kRow = 44, kWidth = 620;

@interface ProblemList () <NSTableViewDataSource, NSTableViewDelegate>
@end

@implementation ProblemList {
    NSArray<LibraryProblem *> *_problems;
    NSTableView *_table;
}

- (instancetype)initWithProblems:(NSArray<LibraryProblem *> *)problems {
    if ((self = [super initWithNibName:nil bundle:nil])) _problems = problems;
    return self;
}

- (void)loadView {
    _table = [NSTableView new];
    NSTableColumn *c = [[NSTableColumn alloc] initWithIdentifier:@"problem"];
    c.width = kWidth - 40;
    [_table addTableColumn:c];
    _table.columnAutoresizingStyle = NSTableViewUniformColumnAutoresizingStyle;
    _table.headerView = nil;
    _table.rowHeight = kRow;
    _table.selectionHighlightStyle = NSTableViewSelectionHighlightStyleNone;
    _table.backgroundColor = NSColor.clearColor;
    _table.dataSource = self;
    _table.delegate = self;
    NSScrollView *s = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, kWidth, 100)];
    s.documentView = _table;
    s.hasVerticalScroller = YES;
    s.drawsBackground = NO;
    self.view = s;
    self.preferredContentSize = NSMakeSize(kWidth, MIN(_problems.count, 9u) * (kRow + _table.intercellSpacing.height) + 20);
}

static NSTextField *line(NSString *s, NSFont *font, NSColor *color) {
    NSTextField *t = [NSTextField labelWithString:s];
    t.font = font;
    t.textColor = color;
    t.lineBreakMode = NSLineBreakByTruncatingTail;
    [t setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    return t;
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)t { return (NSInteger)_problems.count; }
- (NSView *)tableView:(NSTableView *)t viewForTableColumn:(NSTableColumn *)c row:(NSInteger)r {
    LibraryProblem *p = _problems[(NSUInteger)r];
    NSTextField *name = line(p.name ?: p.reason, [NSFont systemFontOfSize:13 weight:NSFontWeightMedium], NSColor.labelColor);
    NSTextField *why = line(p.name ? p.reason : @"", [NSFont systemFontOfSize:11], NSColor.secondaryLabelColor);
    NSButton *b = [NSButton buttonWithTitle:@"Show in Finder" target:self action:@selector(finder:)];
    b.controlSize = NSControlSizeSmall;
    b.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    b.tag = r;
    b.hidden = !p.path;
    NSTableCellView *v = [NSTableCellView new];
    v.toolTip = p.text;   // whole, if it is cut off
    for (NSView *x in @[name, why, b]) { x.translatesAutoresizingMaskIntoConstraints = NO; [v addSubview:x]; }
    [NSLayoutConstraint activateConstraints:@[
        [name.leadingAnchor constraintEqualToAnchor:v.leadingAnchor constant:4], [name.topAnchor constraintEqualToAnchor:v.topAnchor constant:4],
        [name.trailingAnchor constraintLessThanOrEqualToAnchor:b.leadingAnchor constant:-12],
        [why.leadingAnchor constraintEqualToAnchor:name.leadingAnchor], [why.topAnchor constraintEqualToAnchor:name.bottomAnchor constant:2],
        [why.trailingAnchor constraintLessThanOrEqualToAnchor:b.leadingAnchor constant:-12],
        [b.trailingAnchor constraintEqualToAnchor:v.trailingAnchor constant:-4], [b.centerYAnchor constraintEqualToAnchor:v.centerYAnchor],
    ]];
    return v;
}
- (void)finder:(NSButton *)b {
    NSString *p = _problems[(NSUInteger)b.tag].path;
    if (p && self.onFinder) self.onFinder(p);
}
@end
