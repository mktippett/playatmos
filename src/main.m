// PlayAtmos — minimal macOS player for MKV files with Dolby Atmos (E-AC-3 JOC).
//
// Pipeline: MKV --(libavformat demux, stream copy)--> HLS fMP4 segments made on
// demand --(127.0.0.1 HTTP)--> AVPlayer --> Apple's Atmos renderer --> the
// Core Audio output device's speaker layout (e.g. 7.1.4).
#import <Cocoa/Cocoa.h>
#import <AVKit/AVKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreAudio/CoreAudio.h>
#import <MediaPlayer/MediaPlayer.h>
#import "Segmenter.h"
#import "SACD.h"
#import "Album.h"
#import "HLSServer.h"
#import "Subtitles.h"
#import "TrackList.h"
#import "LibraryWindow.h"
#import "Films.h"
#import <os/log.h>

// ---------------------------------------------------------------------------
@interface DropView : NSView
@property (copy) void (^onDrop)(NSArray<NSURL *> *, BOOL add);   // add: ⌥ held, queue instead of playing now
@property (copy) void (^onLayout)(void);
@end
@implementation DropView
- (instancetype)initWithFrame:(NSRect)r {
    if ((self = [super initWithFrame:r])) [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    return self;
}
- (void)resizeSubviewsWithOldSize:(NSSize)o { [super resizeSubviewsWithOldSize:o]; if (self.onLayout) self.onLayout(); }
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)s { return NSDragOperationCopy; }
- (BOOL)performDragOperation:(id<NSDraggingInfo>)s {
    NSArray<NSURL *> *u = [s.draggingPasteboard readObjectsForClasses:@[NSURL.class] options:@{ NSPasteboardURLReadingFileURLsOnlyKey: @YES }];
    if (u.count && self.onDrop) self.onDrop(u, (NSEvent.modifierFlags & NSEventModifierFlagOption) != 0);
    return u.count > 0;
}
@end

// ---------------------------------------------------------------------------
// Shown above the player view (not in its contentOverlayView, which AVKit dims
// while its controls are visible, and audio-only keeps them visible) when a file has no video: cover art (or a
// music-note symbol), title, artist · album, and the audio format.
@interface AudioCard : NSView
- (void)showTitle:(NSString *)title work:(nullable NSString *)work artist:(nullable NSString *)artist album:(nullable NSString *)album
           format:(NSString *)format cover:(nullable NSImage *)cover;
@end
@implementation AudioCard {
    NSImageView *_art;
    NSTextField *_title, *_work, *_sub, *_fmt;
}
static NSTextField *cardLabel(CGFloat size, NSFontWeight w, CGFloat alpha) {
    NSTextField *t = [NSTextField labelWithString:@""];
    t.font = [NSFont systemFontOfSize:size weight:w];
    t.textColor = [NSColor colorWithWhite:1 alpha:alpha];
    t.lineBreakMode = NSLineBreakByTruncatingTail;
    t.maximumNumberOfLines = 1;
    [t setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    return t;
}
- (instancetype)initWithFrame:(NSRect)r {
    if (!(self = [super initWithFrame:r])) return nil;
    _art = [NSImageView imageViewWithImage:[NSImage new]];
    _art.imageScaling = NSImageScaleProportionallyUpOrDown;
    _art.wantsLayer = YES;
    _art.layer.cornerRadius = 6;
    _art.layer.masksToBounds = YES;
    _art.contentTintColor = [NSColor colorWithWhite:1 alpha:0.45];
    [_art.widthAnchor constraintEqualToConstant:128].active = YES;
    [_art.heightAnchor constraintEqualToConstant:128].active = YES;
    _title = cardLabel(20, NSFontWeightSemibold, 1);
    _work = cardLabel(14, NSFontWeightRegular, 0.9);
    _sub = cardLabel(14, NSFontWeightRegular, 0.75);
    _fmt = cardLabel(12, NSFontWeightRegular, 0.5);
    NSStackView *text = [NSStackView stackViewWithViews:@[_title, _work, _sub, _fmt]];
    text.orientation = NSUserInterfaceLayoutOrientationVertical;
    text.alignment = NSLayoutAttributeLeading;
    text.spacing = 4;
    [text setCustomSpacing:10 afterView:_sub];
    NSStackView *row = [NSStackView stackViewWithViews:@[_art, text]];
    row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row.alignment = NSLayoutAttributeCenterY;
    row.spacing = 18;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:row];
    [NSLayoutConstraint activateConstraints:@[
        [row.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
        [row.centerYAnchor constraintEqualToAnchor:self.centerYAnchor constant:0],   // midway between the inline controls' top pills and bottom bar
        [row.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.leadingAnchor constant:24],
        [row.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor constant:-24],
    ]];
    return self;
}
- (void)showTitle:(NSString *)title work:(NSString *)work artist:(NSString *)artist album:(NSString *)album format:(NSString *)format cover:(NSImage *)cover {
    _title.stringValue = title;
    _title.toolTip = title;
    _work.stringValue = work ?: @"";
    _work.toolTip = work;
    _work.hidden = !work.length;
    NSMutableArray *sub = [NSMutableArray array];
    if (artist) [sub addObject:artist];
    if (album) [sub addObject:album];
    _sub.stringValue = [sub componentsJoinedByString:@" · "];
    _sub.hidden = sub.count == 0;
    _fmt.stringValue = format;
    if (cover) _art.image = cover;
    else {
        NSImageSymbolConfiguration *c = [NSImageSymbolConfiguration configurationWithPointSize:64 weight:NSFontWeightLight];
        _art.image = [[NSImage imageWithSystemSymbolName:@"music.note" accessibilityDescription:@"Audio"] imageWithSymbolConfiguration:c];
    }
}
- (NSView *)hitTest:(NSPoint)p { return nil; }   // let clicks reach the player controls
@end

// ---------------------------------------------------------------------------
@interface AppDelegate : NSObject <NSApplicationDelegate, NSMenuDelegate>
@end

@implementation AppDelegate {
    NSWindow *_win;
    AVPlayerView *_pv;
    NSTextField *_hint;
    AVPlayer *_player;
    Segmenter *_seg;
    HLSServer *_server;
    NSString *_deviceUID;       // nil = follow system default output; remembered between launches
    NSUserDefaults *_prefs;     // nil in test runs, so they leave the user's settings alone
    NSMenu *_recentMenu;
    BOOL _restored;             // the open item is the last one of the previous launch and hasn't been played yet
    BOOL _tracking;             // playback has started: the position may be saved
    CFTimeInterval _lastSave;
    NSMenu *_outputMenu;
    NSArray<NSURL *> *_pendingOpen;
    NSMutableArray<QueueItem *> *_items;  // everything opened or queued, in playing order
    NSInteger _cur;             // the open one (-1: none yet); those before it have been played or skipped
    TrackListView *_list;       // below the card when music plays: see refreshList
    NSButton *_listButton;      // on the card; with the number of tracks and items to come
    BOOL _showList;             // the user wants it; remembered between launches
    BOOL _listShown;            // it is on screen
    CGFloat _autoHeight;        // content height set for the list; if the user changed it, it is left alone
    BOOL _musicLayout;          // the window is sized for the card, not for a picture
    NSMutableArray<NSString *> *_skipped; // items passed over on the way to the open one, with the reason
    NSAlert *_alert;            // "Cannot play", while it is up
    BOOL _opening;              // openURL: is working and there is no player yet
    BOOL _ended;                // the open item has played to its end (it may have been restarted since: see isIdle)
    id<NSObject> _activity;     // keeps the Mac awake between two items, while nothing plays
    NSURL *_url;                // file being played
    NSURL *_openedURL;          // what the user opened: _url, or its cue sheet (stress-test hook reopens it)
    CueSheet *_cue;             // nil: no cue sheet
    int _openGen;               // counts openURL: calls, to drop the result of an earlier one
    NSArray<NSString *> *_works;      // for each track, the work it belongs to or @""
    NSArray<NSString *> *_composers;  // for each track, @"" if unknown; empty if none is known
    NSString *_albumComposer;         // if it is the same for all tracks
    NSArray<MediaTrack *> *_tracks;   // from the cue sheet, else the chapters; empty if none
    NSUInteger _trackIndex;     // into _tracks, NSNotFound if none
    double _seekTarget;         // where a track jump is heading (< 0: none pending)
    int _seekGen;
    int _stressLeft;            // PLAYATMOS_STRESS steps remaining
    BOOL _stressStarted;
    Subtitles *_subs;
    SubtitleView *_subView;
    NSMenu *_subMenu;
    NSMenu *_trackMenu;
    NSImage *_cover;
    id _timeObs;
    NSPanel *_infoPanel;        // File ▸ Info
    NSTextView *_infoText;
    NSButton *_mediaInfoButton;
    NSString *_mediaInfo;       // output of the mediainfo CLI for _url, once run
    BOOL _atmosMissed;          // E-AC-3 Atmos, but AVPlayer did not report it
    NSString *_note;            // before the format in the window's subtitle: "Resumed at 5:03"
    int _noteGen;
    NSString *_filmTitle, *_filmYear;   // of the open video, as in the library
    NSString *_playerStatus;    // what AVPlayer reported once the item was ready
    AudioCard *_card;           // shown instead of video for audio-only files
    NSView *_cardBackdrop;      // opaque, in the overlay: hides AVKit's own audio-only placeholder
    LibraryWindow *_library;    // made when first shown
    BOOL _quitting;             // the windows close then too, but not by the user
    BOOL _playerClosed;         // by the user, while a film was open or an item was opening: a film stays paused
    NSTimeInterval _playerLeft; // when the player's window last stopped being the key window
    NSButton *_libraryButton;   // beside the list button
    NSTimeInterval _barTime;    // when the bar's clock was last set
    NSUInteger _startTrack;     // the item being opened starts with this track
    float _volume;              // carried over from item to item
    NSMutableArray *_playerObs; // notification observers tied to the current player
}

// --- Settings: output device, recent files, positions in films ---------------
static NSString *const kDeviceKey = @"outputDeviceUID", *const kRecentKey = @"recentFiles", *const kPositionsKey = @"positions", *const kListKey = @"showTrackList", *const kLastKey = @"lastPlayed", *const kLibraryKey = @"showLibrary";
static const NSUInteger kMaxRecent = 15, kMaxPositions = 100;
static const double kResumeMinDuration = 600;   // shorter files always start at the beginning
static const double kResumeMinPosition = 60;    // barely started
static const double kResumeMaxFraction = 0.95;  // into the credits: finished

- (void)openPrefs {
    // PLAYATMOS_PREFS=<suite>: separate settings, for testing this code. Other test runs keep none.
    const char *suite = getenv("PLAYATMOS_PREFS");
    if (suite) _prefs = [[NSUserDefaults alloc] initWithSuiteName:@(suite)];
    else if (!getenv("PLAYATMOS_VOLUME") && !getenv("PLAYATMOS_STRESS")) _prefs = NSUserDefaults.standardUserDefaults;
    _deviceUID = [_prefs stringForKey:kDeviceKey];
    _showList = [_prefs objectForKey:kListKey] ? [_prefs boolForKey:kListKey] : YES;
}

static BOOL deviceConnected(NSString *uid) {
    CFStringRef u = (__bridge CFStringRef)uid;
    AudioDeviceID dev = kAudioObjectUnknown; UInt32 sz = sizeof dev;
    AudioObjectPropertyAddress a = { kAudioHardwarePropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    return AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, sizeof u, &u, &sz, &dev) == noErr && dev != kAudioObjectUnknown;
}
static UInt32 outputChannels(AudioDeviceID dev) {
    AudioObjectPropertyAddress a = { kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain };
    UInt32 sz = 0, ch = 0;
    if (AudioObjectGetPropertyDataSize(dev, &a, 0, NULL, &sz) || sz == 0) return 0;
    AudioBufferList *bl = calloc(1, sz);
    if (!AudioObjectGetPropertyData(dev, &a, 0, NULL, &sz, bl)) for (UInt32 k = 0; k < bl->mNumberBuffers; k++) ch += bl->mBuffers[k].mNumberChannels;
    free(bl);
    return ch;
}
// More than two outputs, none of them assigned to a speaker in Audio MIDI Setup: macOS plays only stereo there.
static BOOL speakersUnconfigured(AudioDeviceID dev) {
    if (outputChannels(dev) <= 2) return NO;
    AudioObjectPropertyAddress a = { kAudioDevicePropertyPreferredChannelLayout, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain };
    UInt32 sz = 0;
    if (AudioObjectGetPropertyDataSize(dev, &a, 0, NULL, &sz) || sz < sizeof(AudioChannelLayout)) return NO;
    AudioChannelLayout *l = calloc(1, sz);
    BOOL none = !AudioObjectGetPropertyData(dev, &a, 0, NULL, &sz, l) && l->mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelDescriptions && l->mNumberChannelDescriptions > 0;
    for (UInt32 i = 0; none && i < l->mNumberChannelDescriptions; i++) none = l->mChannelDescriptions[i].mChannelLabel == kAudioChannelLabel_Unknown;
    free(l);
    return none;
}
// Rear speakers besides the side ones, as in 7.1 and 7.1.4.  uid: nil for the system default.
static BOOL hasRearSpeakers(NSString *uid) {
    AudioDeviceID dev = kAudioObjectUnknown; UInt32 sz = sizeof dev;
    CFStringRef u = (__bridge CFStringRef)uid;
    AudioObjectPropertyAddress a = { uid ? kAudioHardwarePropertyTranslateUIDToDevice : kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, uid ? sizeof u : 0, uid ? &u : NULL, &sz, &dev) || dev == kAudioObjectUnknown) return NO;
    a = (AudioObjectPropertyAddress){ kAudioDevicePropertyPreferredChannelLayout, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain };
    if (AudioObjectGetPropertyDataSize(dev, &a, 0, NULL, &sz) || sz < sizeof(AudioChannelLayout)) return NO;
    AudioChannelLayout *l = calloc(1, sz);
    int found = 0;   // 1: left, 2: right
    if (!AudioObjectGetPropertyData(dev, &a, 0, NULL, &sz, l) && l->mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelDescriptions)
        for (UInt32 i = 0; i < l->mNumberChannelDescriptions; i++) {
            const AudioChannelLabel c = l->mChannelDescriptions[i].mChannelLabel;
            found |= c == kAudioChannelLabel_RearSurroundLeft ? 1 : c == kAudioChannelLabel_RearSurroundRight ? 2 : 0;
        }
    free(l);
    return found == 3;
}
// The chosen device, or the system default (nil) while it isn't connected.
- (nullable NSString *)outputUID { return _deviceUID && deviceConnected(_deviceUID) ? _deviceUID : nil; }
// Why the player gave up. Its own text for a device that refuses 7.1.4 PCM says nothing ("fmt?").
- (nullable NSString *)playbackProblem:(nullable NSError *)err {
    if (!_seg.sendsPCM714 || err.code != kAudioFormatUnsupportedDataFormatError) return err.localizedDescription;
    AudioDeviceID dev = kAudioObjectUnknown; UInt32 sz = sizeof dev;
    NSString *uid = [self outputUID];
    CFStringRef u = (__bridge CFStringRef)uid, name = NULL;
    AudioObjectPropertyAddress a = { uid ? kAudioHardwarePropertyTranslateUIDToDevice : kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, uid ? sizeof u : 0, uid ? &u : NULL, &sz, &dev);
    a.mSelector = kAudioObjectPropertyName; sz = sizeof name;
    AudioObjectGetPropertyData(dev, &a, 0, NULL, &sz, &name);
    NSString *nm = name ? [NSString stringWithFormat:@"“%@”", CFBridgingRelease(name)] : @"this output device";
    if (outputChannels(dev) >= 12 && speakersUnconfigured(dev))
        return [NSString stringWithFormat:@"macOS can’t play sound with height channels on %@: its speakers are not configured. In Audio MIDI Setup, click Configure Speakers… and choose 7.1.4, or pick another device in the Audio Output menu.", nm];
    return [NSString stringWithFormat:@"macOS can’t play sound with height channels on %@. Pick a device set up for 7.1.4 in the Audio Output menu.", nm];
}

- (void)noteRecent:(NSURL *)url {
    NSMutableArray *r = [([_prefs stringArrayForKey:kRecentKey] ?: @[]) mutableCopy];
    [r removeObject:url.path];
    [r insertObject:url.path atIndex:0];
    if (r.count > kMaxRecent) [r removeObjectsInRange:NSMakeRange(kMaxRecent, r.count - kMaxRecent)];
    [_prefs setObject:r forKey:kRecentKey];
}
- (void)openRecent:(NSMenuItem *)sender { [self playURLs:@[[NSURL fileURLWithPath:sender.representedObject]]]; }
- (void)clearRecent:(id)s { [_prefs removeObjectForKey:kRecentKey]; [_prefs removeObjectForKey:kLastKey]; }

// What the next launch shows, music included.
- (void)saveLast {
    if (!_prefs || !_tracking) return;
    _lastSave = NSProcessInfo.processInfo.systemUptime;
    [_prefs setObject:@{ @"path": _openedURL.path, @"t": @([self position]), @"duration": @(_seg.duration) } forKey:kLastKey];
}
// Launched without a file: show the last one, paused where it was left.
- (void)restoreLast {
    NSString *path = [_prefs dictionaryForKey:kLastKey][@"path"] ?: [_prefs stringArrayForKey:kRecentKey].firstObject;
    if (!path.length) return;
    [_items addObject:[[QueueItem alloc] initWithURL:[NSURL fileURLWithPath:path]]];
    [self openItem:0];
    _restored = YES;
}
// 0 if it had (nearly) finished, or the file has changed since.
- (double)lastPosition {
    NSDictionary *e = [_prefs dictionaryForKey:kLastKey];
    if (!e) return [self savedPosition];
    double t = [e[@"t"] doubleValue], end = _seg.duration;
    if (fabs([e[@"duration"] doubleValue] - end) >= 1 || t > end - 2 || (_seg.hasVideo && t > end * kResumeMaxFraction)) return 0;
    return t;
}
// Films resume where they were left. Entries: path -> { t, duration, date }.
- (void)savePosition {
    [self saveLast];
    if (!_prefs || !_tracking || !_seg.hasVideo || _seg.duration < kResumeMinDuration) return;
    _lastSave = NSProcessInfo.processInfo.systemUptime;
    double t = [self position];
    NSMutableDictionary *d = [([_prefs dictionaryForKey:kPositionsKey] ?: @{}) mutableCopy];
    NSString *key = _openedURL.path;
    if (t < kResumeMinPosition || t > _seg.duration * kResumeMaxFraction) {
        if (!d[key]) return;
        [d removeObjectForKey:key];
    } else d[key] = @{ @"t": @(t), @"duration": @(_seg.duration), @"date": NSDate.date };
    if (d.count > kMaxPositions) {
        NSArray *old = [d keysSortedByValueUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [a[@"date"] compare:b[@"date"]]; }];
        [d removeObjectsForKeys:[old subarrayWithRange:NSMakeRange(0, d.count - kMaxPositions)]];
    }
    [_prefs setObject:d forKey:kPositionsKey];
}
// Saved position of the open file, 0 if none (or if the file has changed since).
- (double)savedPosition {
    if (!_seg.hasVideo || _seg.duration < kResumeMinDuration) return 0;
    NSDictionary *e = [_prefs dictionaryForKey:kPositionsKey][_openedURL.path];
    return e && fabs([e[@"duration"] doubleValue] - _seg.duration) < 1 ? [e[@"t"] doubleValue] : 0;
}
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)a { _quitting = YES; return NSTerminateNow; }
- (void)applicationWillTerminate:(NSNotification *)n { [self savePosition]; }

- (void)applicationDidFinishLaunching:(NSNotification *)n {
    _items = [NSMutableArray array];
    _cur = -1;
    _skipped = [NSMutableArray array];
    [self openPrefs];
    [self buildMenus];
    _win = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 960, 540)
                                       styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable
                                         backing:NSBackingStoreBuffered defer:NO];
    _win.title = @"PlayAtmos";
    _win.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
    _win.releasedWhenClosed = NO;
    DropView *root = [[DropView alloc] initWithFrame:_win.contentView.bounds];
    __weak AppDelegate *ws = self;
    root.onDrop = ^(NSArray<NSURL *> *u, BOOL add) { add ? [ws queueURLs:u] : [ws playURLs:u]; };
    _pv = [[AVPlayerView alloc] initWithFrame:root.bounds];
    _pv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _pv.controlsStyle = AVPlayerViewControlsStyleFloating;
    _pv.showsFullScreenToggleButton = YES;
    [root addSubview:_pv];
    _subView = [[SubtitleView alloc] initWithFrame:_pv.contentOverlayView.bounds];
    _subView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [_pv.contentOverlayView addSubview:_subView];
    _cardBackdrop = [[NSView alloc] initWithFrame:_pv.contentOverlayView.bounds];
    _cardBackdrop.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _cardBackdrop.wantsLayer = YES;
    _cardBackdrop.layer.backgroundColor = [NSColor colorWithWhite:0.08 alpha:1].CGColor;
    _cardBackdrop.hidden = YES;
    [_pv.contentOverlayView addSubview:_cardBackdrop positioned:NSWindowBelow relativeTo:_subView];
    _card = [[AudioCard alloc] initWithFrame:root.bounds];
    _card.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _card.hidden = YES;
    [root addSubview:_card positioned:NSWindowAbove relativeTo:_pv];
    _list = [[TrackListView alloc] initWithFrame:root.bounds];
    _list.hidden = YES;
    _list.onPlay = ^(ListRow *r) { [ws playRow:r andPlay:YES]; };
    _list.onClear = ^{ [ws clearUpcoming:nil]; };
    [root addSubview:_list];
    root.onLayout = ^{ [ws layoutContent]; };
    _listButton = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"list.bullet" accessibilityDescription:@"Track List"] target:self action:@selector(toggleList:)];
    _listButton.bezelStyle = NSBezelStyleRecessed;
    _listButton.showsBorderOnlyWhileMouseInside = YES;
    _listButton.imagePosition = NSImageLeft;
    _listButton.toolTip = @"Show or hide the track list (⌘L)";
    _listButton.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];   // it lies on the dark card
    _listButton.hidden = YES;
    [root addSubview:_listButton positioned:NSWindowAbove relativeTo:_card];   // not in the title bar: long titles run under it
    [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidExitFullScreenNotification object:_win queue:nil usingBlock:^(NSNotification *n) { [ws fitList]; }];
    _playerObs = [NSMutableArray array];
    [self setupRemoteCommands];
    _libraryButton = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"square.grid.2x2" accessibilityDescription:@"Library"] target:self action:@selector(showLibrary:)];
    _libraryButton.bezelStyle = NSBezelStyleRecessed;
    _libraryButton.showsBorderOnlyWhileMouseInside = YES;
    _libraryButton.toolTip = @"Library (⇧⌘L)";
    _libraryButton.appearance = _listButton.appearance;
    [root addSubview:_libraryButton positioned:NSWindowAbove relativeTo:_card];
    _volume = 1;
    [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidResignKeyNotification object:_win queue:nil
                                                usingBlock:^(NSNotification *n) { AppDelegate *s = ws; if (s) s->_playerLeft = NSProcessInfo.processInfo.systemUptime; }];
    _hint = [NSTextField labelWithString:@"Open a file (⌘O) or drop it here"];
    _hint.textColor = NSColor.secondaryLabelColor;
    _hint.font = [NSFont systemFontOfSize:18];
    [_hint sizeToFit];
    _hint.frame = NSMakeRect((root.bounds.size.width - _hint.frame.size.width) / 2, root.bounds.size.height / 2, _hint.frame.size.width, _hint.frame.size.height);
    _hint.autoresizingMask = NSViewMinXMargin | NSViewMaxXMargin | NSViewMinYMargin | NSViewMaxYMargin;
    [root addSubview:_hint];
    _win.contentView = root;
    [_win center];
    // The library, unless the user closed it, and then without the player: its bar is enough.
    BOOL library = _prefs && ([_prefs objectForKey:kLibraryKey] ? [_prefs boolForKey:kLibraryKey] : [self library].hasFolders);
    if (library) [self showLibrary:nil];
    if (!library || !_library.hasFolders) [_win makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    if (_pendingOpen) { [self playURLs:_pendingOpen]; _pendingOpen = nil; }
    else [self restoreLast];
}

- (void)application:(NSApplication *)app openURLs:(NSArray<NSURL *> *)urls {
    if (!_win) { _pendingOpen = urls; return; }
    [self playURLs:urls];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)a { return YES; }

// --- Menus -----------------------------------------------------------------
static NSMenuItem *item(NSString *t, SEL a, NSString *k) { return [[NSMenuItem alloc] initWithTitle:t action:a keyEquivalent:k]; }

- (void)buildMenus {
    NSMenu *bar = [NSMenu new];
    NSMenuItem *appItem = [NSMenuItem new]; [bar addItem:appItem];
    NSMenu *appMenu = [NSMenu new];
    [appMenu addItem:item(@"Hide PlayAtmos", @selector(hide:), @"h")];
    NSMenuItem *others = item(@"Hide Others", @selector(hideOtherApplications:), @"h");
    others.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagOption;
    [appMenu addItem:others];
    [appMenu addItem:item(@"Show All", @selector(unhideAllApplications:), @"")];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItem:item(@"Quit PlayAtmos", @selector(terminate:), @"q")];
    appItem.submenu = appMenu;

    NSMenuItem *fileItem = [NSMenuItem new]; [bar addItem:fileItem];
    NSMenu *file = [[NSMenu alloc] initWithTitle:@"File"];
    [file addItem:item(@"Open…", @selector(openDocument:), @"o")];
    [file addItem:item(@"Add to Queue…", @selector(addToQueue:), @"O")];   // ⇧⌘O
    NSMenuItem *recent = item(@"Open Recent", NULL, @"");
    _recentMenu = [[NSMenu alloc] initWithTitle:@"Open Recent"];
    _recentMenu.delegate = self;
    recent.submenu = _recentMenu;
    [file addItem:recent];
    [file addItem:item(@"Add Folder to Library…", @selector(addLibraryFolder:), @"")];
    [file addItem:item(@"Show in Finder", @selector(showInFinder:), @"R")];   // ⇧⌘R
    [file addItem:item(@"Info", @selector(showInfo:), @"i")];
    [file addItem:item(@"Close Window", @selector(performClose:), @"w")];
    fileItem.submenu = file;

    NSMenuItem *editItem = [NSMenuItem new]; [bar addItem:editItem];   // for the search field and the Info text
    NSMenu *edit = [[NSMenu alloc] initWithTitle:@"Edit"];
    [edit addItem:item(@"Cut", @selector(cut:), @"x")];
    [edit addItem:item(@"Copy", @selector(copy:), @"c")];
    [edit addItem:item(@"Paste", @selector(paste:), @"v")];
    [edit addItem:item(@"Select All", @selector(selectAll:), @"a")];
    editItem.submenu = edit;

    NSMenuItem *playItem = [NSMenuItem new]; [bar addItem:playItem];
    NSMenu *play = [[NSMenu alloc] initWithTitle:@"Playback"];
    [play addItem:item(@"Play/Pause", @selector(togglePlay:), @" ")];
    play.itemArray.lastObject.keyEquivalentModifierMask = 0;
    NSString *right = [NSString stringWithFormat:@"%C", (unichar)NSRightArrowFunctionKey];
    NSString *left = [NSString stringWithFormat:@"%C", (unichar)NSLeftArrowFunctionKey];
    NSMenuItem *f = item(@"Skip Forward 10 s", @selector(skipForward:), right); f.keyEquivalentModifierMask = 0; [play addItem:f];
    NSMenuItem *b = item(@"Skip Back 10 s", @selector(skipBack:), left); b.keyEquivalentModifierMask = 0; [play addItem:b];
    [play addItem:item(@"Start from Beginning", @selector(startOver:), @"")];
    [play addItem:[NSMenuItem separatorItem]];
    [play addItem:item(@"Next Track", @selector(nextTrack:), right)];       // ⌘→
    [play addItem:item(@"Previous Track", @selector(previousTrack:), left)]; // ⌘←
    playItem.submenu = play;

    NSMenuItem *trackItem = [NSMenuItem new]; [bar addItem:trackItem];
    _trackMenu = [[NSMenu alloc] initWithTitle:@"Tracks"];
    _trackMenu.delegate = self;
    trackItem.submenu = _trackMenu;

    NSMenuItem *audioItem = [NSMenuItem new]; [bar addItem:audioItem];
    _outputMenu = [[NSMenu alloc] initWithTitle:@"Audio Output"];
    _outputMenu.delegate = self;   // rebuilt each time it opens
    audioItem.submenu = _outputMenu;

    NSMenuItem *subItem = [NSMenuItem new]; [bar addItem:subItem];
    _subMenu = [[NSMenu alloc] initWithTitle:@"Subtitles"];
    _subMenu.delegate = self;
    subItem.submenu = _subMenu;

    NSMenuItem *viewItem = [NSMenuItem new]; [bar addItem:viewItem];
    NSMenu *view = [[NSMenu alloc] initWithTitle:@"View"];
    NSMenuItem *fs = item(@"Enter Full Screen", @selector(toggleFullScreen:), @"f");
    fs.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagControl;
    [view addItem:fs];
    [view addItem:item(@"Show Track List", @selector(toggleList:), @"l")];
    [view addItem:item(@"Show Player", @selector(showPlayer:), @"P")];     // ⇧⌘P
    [view addItem:item(@"Show Library", @selector(showLibrary:), @"L")];   // ⇧⌘L
    [view addItem:item(@"Find in Library", @selector(findInLibrary:), @"f")];
    viewItem.submenu = view;

    NSMenuItem *windowItem = [NSMenuItem new]; [bar addItem:windowItem];
    NSMenu *window = [[NSMenu alloc] initWithTitle:@"Window"];
    [window addItem:item(@"Minimize", @selector(performMiniaturize:), @"m")];
    windowItem.submenu = window;
    NSApp.mainMenu = bar;
}


// Audio Output menu: system default + every device with output channels.
- (void)menuNeedsUpdate:(NSMenu *)menu {
    [menu removeAllItems];
    if (menu == _recentMenu) {   // not checked for existence: that could hang on an unreachable share
        NSArray<NSString *> *r = [_prefs stringArrayForKey:kRecentKey];
        for (NSString *p in r) {
            NSMenuItem *it = item(shownName(p), @selector(openRecent:), @"");
            it.representedObject = p;
            it.toolTip = p;
            [menu addItem:it];
        }
        if (r.count) [menu addItem:[NSMenuItem separatorItem]];
        [menu addItem:item(@"Clear Menu", r.count ? @selector(clearRecent:) : NULL, @"")];
        return;
    }
    if (menu == _trackMenu) {   // the same rows as the list in the window
        for (ListRow *r in [self listRows]) {
            BOOL plays = r.kind == ListRowItem || r.kind == ListRowTrack;
            if (r.kind == ListRowQueue || (r.kind == ListRowAlbum && menu.numberOfItems)) [menu addItem:[NSMenuItem separatorItem]];
            NSMutableString *t = [NSMutableString string];
            if (r.number) [t appendFormat:@"%@   ", r.number];
            [t appendString:r.title];
            if (r.item.problem && r.kind == ListRowItem) [t appendFormat:@"   (skipped: %@)", r.item.problem];
            else if (r.detail.length) [t appendFormat:@"   (%@)", r.detail];
            NSMenuItem *it = item(t, plays ? @selector(chooseRow:) : NULL, @"");
            it.representedObject = r;
            it.indentationLevel = plays ? 1 : 0;
            it.state = r.playing ? NSControlStateValueOn : NSControlStateValueOff;
            [menu addItem:it];
        }
        if (!menu.numberOfItems) [menu addItem:item(@"No Tracks or Chapters", NULL, @"")];
        [menu addItem:[NSMenuItem separatorItem]];
        [menu addItem:item(@"Clear Upcoming", [self upcoming] ? @selector(clearUpcoming:) : NULL, @"")];
        return;
    }
    if (menu == _subMenu) {
        NSMenuItem *off = item(@"Off", @selector(chooseSubtitle:), @"");
        off.state = _subs.selectedTrack == nil ? NSControlStateValueOn : NSControlStateValueOff;
        [menu addItem:off];
        if (_subs.tracks.count) [menu addItem:[NSMenuItem separatorItem]];
        for (SubtitleTrack *t in _subs.tracks) {
            NSMenuItem *it = item(t.label, @selector(chooseSubtitle:), @"");
            it.representedObject = t;
            it.state = t == _subs.selectedTrack ? NSControlStateValueOn : NSControlStateValueOff;
            [menu addItem:it];
        }
        return;
    }
    NSMenuItem *def = item(@"System Default", @selector(chooseOutput:), @"");
    def.representedObject = nil;
    def.state = _deviceUID == nil ? NSControlStateValueOn : NSControlStateValueOff;
    [menu addItem:def];
    if (_deviceUID && !deviceConnected(_deviceUID)) {
        def.state = NSControlStateValueMixed;
        [menu addItem:item(@"Chosen device not connected, using System Default", NULL, @"")];
    }
    [menu addItem:[NSMenuItem separatorItem]];
    AudioObjectPropertyAddress a = { kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    UInt32 sz = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &a, 0, NULL, &sz)) return;
    AudioDeviceID *ids = malloc(sz);
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &sz, ids);
    NSMutableArray<NSMenuItem *> *unset = [NSMutableArray array];   // listed last, under one heading
    for (UInt32 i = 0; i < sz / sizeof(AudioDeviceID); i++) {
        UInt32 ch = outputChannels(ids[i]);
        if (ch == 0) continue;
        CFStringRef name = NULL, uid = NULL; UInt32 s = sizeof(CFStringRef);
        AudioObjectPropertyAddress pn = { kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        AudioObjectGetPropertyData(ids[i], &pn, 0, NULL, &s, &name);
        pn.mSelector = kAudioDevicePropertyDeviceUID;
        AudioObjectGetPropertyData(ids[i], &pn, 0, NULL, &s, &uid);
        if (!uid) { if (name) CFRelease(name); continue; }
        NSString *u = CFBridgingRelease(uid), *nm = name ? CFBridgingRelease(name) : u;
        NSMenuItem *it = item([NSString stringWithFormat:@"%@  (%u ch)", nm, ch], @selector(chooseOutput:), @"");
        it.representedObject = u;
        it.state = [_deviceUID isEqualToString:u] ? NSControlStateValueOn : NSControlStateValueOff;
        if (speakersUnconfigured(ids[i])) [unset addObject:it]; else [menu addItem:it];
    }
    free(ids);
    if (!unset.count) return;
    [menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *head;
    if (@available(macOS 14.0, *)) head = [NSMenuItem sectionHeaderWithTitle:@"Speakers not configured"];
    else head = item(@"Speakers not configured", NULL, @"");
    head.toolTip = @"Plays in stereo. Set the speakers in Audio MIDI Setup.";
    [menu addItem:head];
    for (NSMenuItem *it in unset) [menu addItem:it];
}

- (void)chooseSubtitle:(NSMenuItem *)sender {
    [_subs selectTrack:sender.representedObject];
    _subView.cues = @[]; [_subView setNeedsDisplay:YES];
}

- (void)chooseOutput:(NSMenuItem *)sender {
    _deviceUID = sender.representedObject;
    if (_deviceUID) [_prefs setObject:_deviceUID forKey:kDeviceKey]; else [_prefs removeObjectForKey:kDeviceKey];
    _player.audioOutputDeviceUniqueID = [self outputUID];
}

// --- Actions ---------------------------------------------------------------
static NSArray<NSURL *> *askForFiles(NSString *prompt) {
    for (NSURL *in = nil;;) {
        NSOpenPanel *p = [NSOpenPanel openPanel];
        p.allowsMultipleSelection = YES;
        p.canChooseDirectories = YES;   // a folder of tracks plays as an album
        p.prompt = prompt;
        if (in) {
            p.directoryURL = in;
            p.message = [NSString stringWithFormat:@"“%@” has no tracks of its own. Choose a folder in it.", in.lastPathComponent];
        }
        if ([p runModal] != NSModalResponseOK) return @[];
        NSArray<NSURL *> *urls = p.URLs;
        if (urls.count != 1 || ![Album onlyFoldersIn:urls[0].path]) return urls;
        in = urls[0];   // nothing to play in it, only folders: go on choosing in there
    }
}
- (void)openDocument:(id)sender { [self playURLs:askForFiles(@"Open")]; }
- (void)addToQueue:(id)sender { [self queueURLs:askForFiles(@"Add to Queue")]; }

// --- Library: albums are played and queued like anything else ------------------
- (LibraryWindow *)library {
    if (_library) return _library;
    // Test runs have an index of their own, and those without settings a temporary one.
    const char *suite = getenv("PLAYATMOS_PREFS");
    NSString *base = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    NSString *dir = suite ? [NSTemporaryDirectory() stringByAppendingPathComponent:@(suite)]
                  : _prefs ? [base stringByAppendingPathComponent:@"PlayAtmos"]
                  : [NSTemporaryDirectory() stringByAppendingFormat:@"playatmos-library-%d", getpid()];
    _library = [[LibraryWindow alloc] initWithMusic:[[Library alloc] initWithDirectory:[dir stringByAppendingPathComponent:@"Library"] kind:LibraryMusic]
                                              movies:[[Library alloc] initWithDirectory:[dir stringByAppendingPathComponent:@"Movies"] kind:LibraryMovies] prefs:_prefs tokenFile:[dir stringByAppendingPathComponent:@"tmdb-token"]];
    __weak AppDelegate *ws = self;
    _library.watched = ^double(NSString *path) {
        AppDelegate *s = ws;
        NSDictionary *e = s ? [s->_prefs dictionaryForKey:kPositionsKey][[NSURL fileURLWithPath:path].path] : nil;   // as savePosition writes it
        double d = [e[@"duration"] doubleValue];
        return d > 0 ? [e[@"t"] doubleValue] / d : 0;
    };
    _library.onPlay = ^(NSArray<NSURL *> *u, BOOL add, BOOL film) {
        if (add) { [ws queueURLs:u]; return; }
        if (u.count > 1) [ws dropWaiting:u];
        [ws playURLs:u inPlayer:film];
    };
    _library.onPlayTrack = ^(NSArray<NSURL *> *u, NSUInteger k) { [ws playAlbum:u fromTrack:k]; };
    PlayerBar *bar = _library.bar;
    bar.onPlayPause = ^{ [ws togglePlay:nil]; };
    bar.onPrevious = ^{ [ws previousTrack:nil]; };
    bar.onNext = ^{ [ws nextTrack:nil]; };
    // Music in the library has a page there; films, and music from elsewhere, have only the player.
    bar.onOpen = ^{ AppDelegate *s = ws; if (s && ![s->_library togglePlayingPage]) [s togglePlayer]; };
    _library.onQueueRow = ^(ListRow *r) {
        AppDelegate *s = ws;
        if (!s) return;
        // A click on what plays must not start it again; if it is paused, it goes on.
        BOOL done = r.item.problem || [s isIdle];
        if (r.item != [s openItem] || done) [s playRow:r andPlay:YES];
        else if (!s->_opening && s->_player.rate == 0) [s resume];
    };
    _library.onClearQueue = ^{ [ws clearUpcoming:nil]; };
    bar.onSeek = ^(double t) { AppDelegate *s = ws; [s seekTo:t + [s shownTrack].start]; };
    bar.onVolume = ^(float v) { AppDelegate *s = ws; if (s) s->_volume = s->_player.volume = v; };   // also while nothing is open yet
    // Closing the last window quits, and the library is there again next time; but music goes on, in the player.
    [NSNotificationCenter.defaultCenter addObserverForName:NSWindowWillCloseNotification object:_library.window queue:nil
                                                usingBlock:^(NSNotification *n) {
        AppDelegate *s = ws;
        if (!s || s->_quitting) return;
        BOOL hidden = [s playerHidden];
        if (hidden && !s->_opening && s->_player.rate == 0) return;
        [s->_prefs setBool:NO forKey:kLibraryKey];
        if (hidden) [s showPlayer:nil];
    }];
    // With the library open, closing the player doesn't quit: music goes on, a film stops.
    [NSNotificationCenter.defaultCenter addObserverForName:NSWindowWillCloseNotification object:_win queue:nil
                                                usingBlock:^(NSNotification *n) { 
        AppDelegate *s = ws;
        if (!s || s->_quitting) return;
        [s savePosition];
        s->_playerClosed = s->_opening || s->_seg.hasVideo;
        if (s->_seg.hasVideo) [s->_player pause];
    }];
    return _library;
}
- (void)showLibrary:(id)s {
    [[self library] show];
    _library.playingPath = [self playingPath];
    [self updateBar];
    [_prefs setBool:YES forKey:kLibraryKey];
}
- (void)findInLibrary:(id)s {
    if (!_library.window.visible) [self showLibrary:nil];
    [_library find];
}
- (void)showPlayer:(id)s { _playerClosed = NO; [_win makeKeyAndOrderFront:nil]; }
- (BOOL)playerHidden { return !_win.visible && !_win.miniaturized; }
// A click on the bar brings the library to the front, so the player was in front if it was the key window until just now.
- (void)togglePlayer {
    BOOL front = _win.visible && (_win.orderedIndex < _library.window.orderedIndex || NSProcessInfo.processInfo.systemUptime - _playerLeft < 1);
    if (front) [_win performClose:nil]; else [self showPlayer:nil];
}
- (void)updateBar {
    if (!_library) return;
    _library.barShown = [self openItem] != nil;
    _library.playingTrack = _tracks.count ? _trackIndex : 0;
    _library.queueRows = [self queueRows];
    if (!_library.barShown) return;
    _library.bar.opensAlbum = _library.playingHasPage;
    BOOL ready = _seg && !_opening;
    NSString *work = [self shownTrack] ? _works[_trackIndex] : nil;
    NSMutableArray *d = [NSMutableArray array];
    if (work.length) [d addObject:work];
    if (ready && [self displayComposer]) [d addObject:[self displayComposer]];
    if (ready && _seg.hasVideo && _filmYear) [d addObject:_filmYear];
    if (ready && [self displayArtist]) [d addObject:[self displayArtist]];
    if (ready && [self displayAlbum]) [d addObject:[self displayAlbum]];
    [_library.bar showTitle:[self shownTrack] ? [self shortTitle:_trackIndex] : [self openItem].name
                     detail:ready ? [d componentsJoinedByString:@" · "] : [self openItem].problem ?: @"Opening…"
                     format:ready ? [self formatLine] : nil cover:_cover film:_seg.hasVideo];
    [_library.bar enablePrevious:!_opening && [self hasPrevious] next:[self hasNext]];
    [self updateBarTime];
}
// The clock runs over the current track, as in Now Playing.
- (void)updateBarTime {
    if (!_library.barShown) return;
    MediaTrack *t = [self shownTrack];
    double end = t ? [self endOfTrack:_trackIndex] : _seg.duration;
    [_library.bar showTime:MAX(0, [self position] - t.start) of:end - t.start playing:_player.rate != 0 volume:_player ? _player.volume : _volume];
}
- (void)addLibraryFolder:(id)s { [self showLibrary:nil]; [_library addFolder]; }

// --- Queue: items opened one after the other, each as if the user had opened it ---
// Several items at once: by name (Finder's order is arbitrary), without what lies beside the
// media, and without a cue sheet whose audio file is there too (the audio opens with its sheet).
static NSArray<NSURL *> *playable(NSArray<NSURL *> *urls) {
    if (urls.count < 2) return urls;
    NSSet *beside = [NSSet setWithArray:@[@"jpg", @"jpeg", @"png", @"gif", @"webp", @"bmp", @"tif", @"tiff", @"heic", @"pdf", @"txt", @"log",
                                          @"nfo", @"xml", @"md5", @"m3u", @"m3u8", @"srt", @"ass", @"ssa", @"sup", @"idx", @"sub", @"vtt"]];
    NSMutableArray<NSURL *> *r = [NSMutableArray array];
    NSMutableSet *media = [NSMutableSet set];
    for (NSURL *u in urls) {
        NSString *ext = u.pathExtension.lowercaseString;
        if ([beside containsObject:ext]) continue;
        [r addObject:u];
        if (![ext isEqualToString:@"cue"]) [media addObject:u.path.stringByDeletingPathExtension];
    }
    [r filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSURL *u, NSDictionary *b) {
        return ![u.pathExtension.lowercaseString isEqualToString:@"cue"] || ![media containsObject:u.path.stringByDeletingPathExtension];
    }]];
    [r sortUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) { return [a.path localizedStandardCompare:b.path]; }];
    return r.count ? r : @[urls[0]];   // nothing playable: let the first one say why
}
static NSArray<QueueItem *> *queueItems(NSArray<NSURL *> *urls) {
    NSMutableArray *r = [NSMutableArray array];
    for (NSURL *u in urls) [r addObject:[[QueueItem alloc] initWithURL:u]];
    return r;
}
// Play the first now and the others right after it; what was queued before stays, behind them.
- (void)playURLs:(NSArray<NSURL *> *)urls { [self playURLs:urls inPlayer:YES]; }
// inPlayer: show its window; from the library, music needs only the bar.
- (void)playURLs:(NSArray<NSURL *> *)urls inPlayer:(BOOL)show {
    urls = playable(urls);
    if (!urls.count) return;
    if (show) [self showPlayer:nil];
    [_skipped removeAllObjects];
    if (urls.count == 1 && _cur >= 0 && [_items[(NSUInteger)_cur].url.path isEqualToString:urls[0].path]) { [self openItem:_cur]; return; }   // again
    if (_restored) { [_items removeObjectAtIndex:(NSUInteger)_cur]; _cur--; }   // only shown, never played
    [_items insertObjects:queueItems(urls) atIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange((NSUInteger)(_cur + 1), urls.count)]];
    [self openItem:_cur + 1];
}
// Other discs of the set may be waiting from before, right after the open item: they would play twice.
- (void)dropWaiting:(NSArray<NSURL *> *)urls {
    NSArray *paths = [urls valueForKey:@"path"];
    NSUInteger k = (NSUInteger)(_cur + 1);
    while (k < _items.count && [paths containsObject:_items[k].url.path]) [_items removeObjectAtIndex:k];
}
// The discs after the first follow, as when the whole set is played.
- (void)playAlbum:(NSArray<NSURL *> *)urls fromTrack:(NSUInteger)k {
    [self dropWaiting:urls];
    if (_player && !_opening && _player.currentItem.status != AVPlayerItemStatusFailed && samePath([self playingPath], urls[0].path) && (k < _tracks.count || !k)) {
        NSArray *rest = queueItems([urls subarrayWithRange:NSMakeRange(1, urls.count - 1)]);
        [_items insertObjects:rest atIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange((NSUInteger)(_cur + 1), rest.count)]];
        [self updateCommands];
        _startTrack = k;   // if it isn't ready yet, waitForReady goes there
        [self seekTo:k < _tracks.count ? _tracks[k].start : 0];
        [self resume];
        return;
    }
    [self playURLs:urls inPlayer:NO];
    _startTrack = k;
}
- (void)queueURLs:(NSArray<NSURL *> *)urls {
    urls = playable(urls);
    if (!urls.count) return;
    [_items addObjectsFromArray:queueItems(urls)];
    os_log(OS_LOG_DEFAULT, "PlayAtmos: queued %lu, now %lu waiting", (unsigned long)urls.count, (unsigned long)[self upcoming]);
    if ([self isIdle]) [self playNext]; else [self updateCommands];
}
- (NSUInteger)upcoming { return _items.count - (NSUInteger)(_cur + 1); }
// As the library lists it: an album of one file by that file, also if its folder or cue sheet was opened.
- (nullable NSString *)playingPath { return [self openItem] ? _url.path : nil; }
- (nullable QueueItem *)openItem { return _cur >= 0 ? _items[(NSUInteger)_cur] : nil; }
// The last earlier item that could be opened, -1 if there is none.
- (NSInteger)earlierItem {
    NSInteger k = _cur - 1;
    while (k >= 0 && _items[(NSUInteger)k].problem) k--;
    return MAX(k, -1);
}
// Nothing is playing or paused: no item, one that failed, or one that stopped at its end.
- (BOOL)isIdle {
    if (_opening) return NO;
    AVPlayerItem *it = _player.currentItem;
    if (!it || it.status == AVPlayerItemStatusFailed) return YES;
    return _ended && _player.rate == 0 && [self position] > CMTimeGetSeconds(it.duration) - 1;
}
- (void)playNext { [_skipped removeAllObjects]; [self openNext]; }
- (void)openNext { if ([self upcoming]) [self openItem:_cur + 1]; }
- (void)openItem:(NSInteger)k {
    _restored = _playerClosed = NO;
    _startTrack = 0;
    _cur = k;
    QueueItem *it = _items[(NSUInteger)k];
    it.problem = nil;
    os_log(OS_LOG_DEFAULT, "PlayAtmos: item %ld of %lu: %{public}s", (long)k + 1, (unsigned long)_items.count, it.url.lastPathComponent.UTF8String);
    [self openURL:it.url];
}
- (void)itemEnded {
    os_log(OS_LOG_DEFAULT, "PlayAtmos: played to the end");
    _ended = YES;
    [self playNext];
}
// The open item can't be played at all: go on with the queue, or say so if nothing is left.
// (A failure during playback only stops: a share that went away would use up the whole queue.)
- (void)openFailed:(NSString *)msg {
    _opening = NO; _activity = nil;
    _note = nil; _noteGen++;
    _win.subtitle = @"";
    os_log(OS_LOG_DEFAULT, "PlayAtmos: cannot open %{public}s: %{public}s", _openedURL.lastPathComponent.UTF8String, msg.UTF8String ?: "");
    if (_restored) {   // gone, or on a share that isn't mounted: start blank, without a message
        _restored = NO;
        [_items removeObjectAtIndex:(NSUInteger)_cur--];
        _pv.player = nil; _player = nil;
        _win.title = @"PlayAtmos";
        _hint.hidden = NO;
        [self updateCommands];
        [self openNext];   // queued meanwhile
        return;
    }
    [self openItem].problem = msg ?: @"cannot be played";
    if (![self upcoming]) { [self updateCommands]; [self fail:msg]; return; }
    [_skipped addObject:[NSString stringWithFormat:@"%@: %@", _openedURL.lastPathComponent, [self openItem].problem]];
    [self openNext];
}
- (void)chooseRow:(NSMenuItem *)sender { [self playRow:sender.representedObject andPlay:NO]; }
// A track is a jump (the menu leaves a paused player paused), another item is opened; nothing is dropped.
- (void)playRow:(ListRow *)r andPlay:(BOOL)play {
    NSUInteger k = r.item ? [_items indexOfObjectIdenticalTo:r.item] : NSNotFound;
    if (k == NSNotFound) return;
    if ((NSInteger)k != _cur || (!_opening && (!_player || _player.currentItem.status == AVPlayerItemStatusFailed))) {
        if (r.kind == ListRowTrack && (NSInteger)k != _cur) return;   // the item changed while the menu was open
        [_skipped removeAllObjects];
        [self openItem:(NSInteger)k];
        return;
    }
    if (!_player) return;
    if (r.kind == ListRowTrack) [self goToTrack:r.track]; else [self seekTo:0];
    if (play) [_player play];
}
- (void)clearUpcoming:(id)s {
    [_items removeObjectsInRange:NSMakeRange((NSUInteger)(_cur + 1), [self upcoming])];
    [self updateCommands];
}
- (BOOL)hasNext { return [self upcoming] || (_tracks.count && _trackIndex + 1 < _tracks.count); }
- (BOOL)hasPrevious { return _tracks.count || [self earlierItem] >= 0; }
// After any change of item, track or queue: media keys and the list. Control Center shows either the 10 s skips or the track buttons.
- (void)updateCommands {
    MPRemoteCommandCenter *cc = MPRemoteCommandCenter.sharedCommandCenter;
    BOOL music = _seg && !_seg.hasVideo && (_tracks.count || _items.count > 1);
    cc.nextTrackCommand.enabled = [self hasNext];
    cc.previousTrackCommand.enabled = [self hasPrevious];
    cc.skipForwardCommand.enabled = cc.skipBackwardCommand.enabled = !music;
    _library.playingPath = [self playingPath];
    [self refreshList];
    [self updateBar];
}

// --- The list: earlier items, the open item with its tracks, the queue ---------
- (NSArray<ListRow *> *)listRows {
    NSMutableArray<ListRow *> *rows = [NSMutableArray array];
    ListRow *(^add)(ListRowKind, QueueItem *, NSString *, NSString *) = ^(ListRowKind kind, QueueItem *it, NSString *title, NSString *detail) {
        ListRow *r = [ListRow new];
        r.kind = kind; r.item = it; r.title = title; r.detail = detail;
        [rows addObject:r];
        return r;
    };
    for (NSUInteger i = 0; i < _items.count; i++) {
        QueueItem *it = _items[i];
        if ((NSInteger)i == _cur + 1) add(ListRowQueue, nil, @"Queue", @"");
        if ((NSInteger)i != _cur || !_seg || !_tracks.count) {
            ListRow *r = add(ListRowItem, it, it.name, (NSInteger)i == _cur && _seg ? trackClock(_seg.duration) : @"");
            r.past = (NSInteger)i < _cur;
            r.playing = (NSInteger)i == _cur && !it.problem;
            r.note = it.problem;
            continue;
        }
        BOOL film = _seg.hasVideo;   // chapters: when they start; tracks: how long they are
        add(ListRowAlbum, it, it.name, [NSString stringWithFormat:@"%lu %@ · %@", (unsigned long)_tracks.count, film ? @"chapters" : @"tracks", trackClock(_seg.duration)]).note = film || [_albumComposer isEqualToString:_seg.albumArtist ?: @""] ? nil : _albumComposer;
        NSArray<NSString *> *workComposers, *composers = composerNotes(film ? @[] : _composers, _works, &workComposers);
        for (NSUInteger k = 0; k < _tracks.count; k++) {
            MediaTrack *t = _tracks[k];
            NSString *work = _works[k];
            if (work.length && (k == 0 || ![_works[k - 1] isEqualToString:work])) {
                NSUInteger e = k;
                while (e + 1 < _tracks.count && [_works[e + 1] isEqualToString:work]) e++;
                add(ListRowWork, it, work, film ? @"" : trackClock([self endOfTrack:e] - t.start)).note = workComposers[k].length ? workComposers[k] : nil;
            }
            ListRow *r = add(ListRowTrack, it, [self shortTitle:k], trackClock(film ? t.start : [self endOfTrack:k] - t.start));
            r.number = [NSString stringWithFormat:@"%d", t.number];
            NSString *performer = t.performer && ![t.performer isEqualToString:_cue.performer ?: _seg.albumArtist] ? t.performer : nil;
            r.note = !composers[k].length ? performer : performer && ![performer isEqualToString:composers[k]] ? [NSString stringWithFormat:@"%@ · %@", composers[k], performer] : composers[k];
            r.track = k;
            r.inWork = work.length > 0;
            r.playing = k == _trackIndex;
        }
    }
    return rows;
}
// For the library's bar: what plays and what follows; the tracks are on the album's page.
- (NSArray<ListRow *> *)queueRows {
    NSMutableArray<ListRow *> *rows = [NSMutableArray array];
    if (_cur < 0) return rows;
    ListRow *(^add)(ListRowKind, QueueItem *, NSString *) = ^(ListRowKind kind, QueueItem *it, NSString *title) {
        ListRow *r = [ListRow new];
        r.kind = kind; r.item = it; r.title = title; r.note = it.problem;
        [rows addObject:r];
        return r;
    };
    add(ListRowSection, nil, @"Now Playing");
    ListRow *now = add(ListRowItem, [self openItem], [self openItem].name);
    now.playing = ![self openItem].problem;
    if (now.playing && [self shownTrack]) now.note = [self shortTitle:_trackIndex];
    if (![self upcoming]) { add(ListRowSection, nil, @"Nothing queued").past = YES; return rows; }
    add(ListRowQueue, nil, @"Queue");
    for (NSUInteger i = (NSUInteger)(_cur + 1); i < _items.count; i++) add(ListRowItem, _items[i], _items[i].name);
    return rows;
}
- (double)endOfTrack:(NSUInteger)k { return k + 1 < _tracks.count ? _tracks[k + 1].start : _seg.duration; }
// Without the work, which is shown on its own.
- (NSString *)shortTitle:(NSUInteger)k {
    NSString *t = _tracks[k].title;
    return _works[k].length ? [t substringFromIndex:_works[k].length + 2] : t;
}
- (void)refreshList {
    _list.rows = [self listRows];
    NSUInteger left = [self upcoming];
    if (_tracks.count) left += _trackIndex < _tracks.count ? _tracks.count - 1 - _trackIndex : _tracks.count;
    _listButton.title = left ? [NSString stringWithFormat:@"%lu", (unsigned long)left] : @"";
    [self updateLayout];
}
- (void)toggleList:(id)s {
    _showList = !_showList;
    [_prefs setBool:_showList forKey:kListKey];
    [self updateLayout];
}
static const CGFloat kCardHeight = 260, kListMin = 100, kListMax = 380;
- (BOOL)hasList { return _musicLayout && (_tracks.count || _items.count > 1); }
- (CGFloat)listHeight { return MIN(MAX(_list.naturalHeight, kListMin), kListMax); }
- (void)updateLayout {
    if (_opening) return;   // the next item's tracks aren't known yet: keep the window as it is
    _listButton.hidden = ![self hasList];
    BOOL show = _showList && [self hasList];
    if (show == _listShown) {   // a longer album or queue: more room, unless the user chose the size
        CGFloat h = _win.contentView.frame.size.height, want = kCardHeight + [self listHeight];
        if (show && h == _autoHeight && want > h) [self setContentHeight:want];
        return;
    }
    CGFloat top = _pv.frame.size.height;
    _listShown = show;
    if (_musicLayout) [self setContentHeight:show ? kCardHeight + [self listHeight] : top];
    [self layoutContent];
}
// The window's top edge stays where it is, unless the bottom would leave the screen.
- (void)setContentHeight:(CGFloat)h {
    if (_win.styleMask & NSWindowStyleMaskFullScreen) return;
    NSRect old = _win.frame, fr = [_win frameRectForContentRect:NSMakeRect(0, 0, _win.contentView.frame.size.width, h)];
    NSRect vis = (_win.screen ?: NSScreen.mainScreen).visibleFrame;
    fr.size.height = MIN(fr.size.height, vis.size.height);
    fr.origin = NSMakePoint(old.origin.x, MAX(NSMaxY(old) - fr.size.height, NSMinY(vis)));
    [_win setFrame:fr display:YES animate:_win.visible];
    _autoHeight = _win.contentView.frame.size.height;
}
// Out of full screen the window gets its old size back, which may have no room for the list.
- (void)fitList {
    if (_listShown && _win.contentView.frame.size.height < kCardHeight + kListMin) [self setContentHeight:kCardHeight + [self listHeight]];
}
- (void)layoutContent {
    NSRect b = _win.contentView.bounds, top = b;
    if (_listShown) {
        top.size.height = MIN(b.size.height, MAX(kCardHeight, round(b.size.height * 0.4)));
        top.origin.y = b.size.height - top.size.height;
        _list.frame = NSMakeRect(0, 0, b.size.width, top.origin.y);
    }
    _list.hidden = !_listShown;
    _pv.frame = top;
    _card.frame = top;
    _listButton.frame = NSMakeRect(NSMaxX(top) - 76, NSMinY(top) + 48, 64, 24);   // right above the controls
    _libraryButton.frame = NSMakeRect(NSMaxX(top) - 112, NSMinY(top) + 48, 32, 24);
    _libraryButton.hidden = !_musicLayout && _hint.hidden;   // not over a film
}

- (void)togglePlay:(id)s { if (!_player) return; if (_player.rate == 0) [self resume]; else [_player pause]; }
- (void)resume {
    if (_seg.hasVideo && [self playerHidden]) [self showPlayer:nil];
    _playerClosed = NO;
    [_player play];
}
- (void)skipBy:(double)d {
    if (!_player) return;
    CMTime t = CMTimeAdd(_player.currentTime, CMTimeMakeWithSeconds(d, 600));
    if (CMTimeGetSeconds(t) < 0) t = kCMTimeZero;
    [_player seekToTime:t];
}
- (void)skipForward:(id)s { [self skipBy:10]; }
- (void)skipBack:(id)s { [self skipBy:-10]; }

// --- Tracks (cue sheet or chapters): a track change is a seek in the same file ---
- (double)position {
    double t = _seekTarget >= 0 ? _seekTarget : CMTimeGetSeconds(_player.currentTime);
    return isfinite(t) ? t : 0;
}
- (void)goToTrack:(NSUInteger)k { if (k < _tracks.count) [self seekTo:_tracks[k].start]; }
- (void)startOver:(id)s { [self seekTo:0]; }
- (void)seekTo:(double)t {
    if (!_player) return;
    // Until the seek lands the player still reports the old time; use the target, so
    // pressing Next twice quickly advances two tracks.
    _seekTarget = t;
    int gen = ++_seekGen;
    __weak AppDelegate *ws = self;
    [_player seekToTime:CMTimeMakeWithSeconds(_seekTarget, 48000) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(BOOL done) {
        dispatch_async(dispatch_get_main_queue(), ^{
            AppDelegate *s = ws;
            if (!s || s->_seekGen != gen) return;
            s->_seekTarget = -1;
            [s updateTrack];
            [s updateNowPlayingTime];
            [s updateBarTime];
        });
    }];
    [self updateTrack];
}
// After the last track: the next item in the queue.
- (void)nextTrack:(id)s {
    NSUInteger k = _tracks.count ? trackIndexAt(_tracks, [self position]) + 1 : 0;
    if (k < _tracks.count) [self goToTrack:k]; else [self playNext];
}
// Like other players: back to the start of this track, or within its first 3 s to the previous one
// (from the first track: the item before).
- (void)previousTrack:(id)s {
    NSUInteger k = _tracks.count ? trackIndexAt(_tracks, [self position]) : 0;
    double start = _tracks.count ? _tracks[k].start : 0;
    if ([self position] - start >= 3) [self seekTo:start];
    else if (k > 0) [self goToTrack:k - 1];
    else if ([self earlierItem] >= 0) { [_skipped removeAllObjects]; [self openItem:[self earlierItem]]; }
    else [self seekTo:start];
}
- (void)showInFinder:(id)s { [_library revealCurrent]; }
- (BOOL)validateMenuItem:(NSMenuItem *)it {
    if (it.action == @selector(showInFinder:)) return _library.window.mainWindow && _library.hasCurrent;   // not with the player in front
    if (it.action == @selector(nextTrack:)) return _player && [self hasNext];
    if (it.action == @selector(startOver:) || it.action == @selector(togglePlay:) || it.action == @selector(skipForward:) || it.action == @selector(skipBack:)) return _player != nil;
    if (it.action == @selector(previousTrack:)) return !_opening && [self hasPrevious];
    if (it.action == @selector(toggleList:)) { it.title = _showList ? @"Hide Track List" : @"Show Track List"; return [self hasList]; }
    return YES;
}
// The track shown on the card and in Now Playing. Films keep their own title: their
// chapters are only in the menu.
- (nullable MediaTrack *)shownTrack {
    return _seg && !_seg.hasVideo && _trackIndex < _tracks.count ? _tracks[_trackIndex] : nil;
}
// Follow the playhead (called by the time observer).
- (void)updateTrack {
    NSUInteger k = trackIndexAt(_tracks, [self position]);
    if (k == _trackIndex) return;
    _trackIndex = k;
    MediaTrack *t = _tracks[k];
    os_log(OS_LOG_DEFAULT, "PlayAtmos: track %lu/%lu at %.3f: %{public}s", (unsigned long)k + 1, (unsigned long)_tracks.count, [self position], t.title.UTF8String);
    [self updateCommands];
    if (_seg && !_opening) [self updateSubtitle];
    if (![self shownTrack] || _card.hidden) return;   // not ready yet: waitForReady shows it
    [self showCard];
    [self showNowPlaying];
}
- (void)setTracksFrom:(nullable CueSheet *)cue segmenter:(nullable Segmenter *)seg {
    _cue = cue;
    _tracks = cue ? cue.tracks : seg.chapters.count > 1 ? seg.chapters : @[];
    if (seg) {   // entries past the end can't be played
        double end = seg.duration;
        _tracks = [_tracks filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(MediaTrack *t, NSDictionary *b) { return t.start < end; }]];
    }
    _works = trackWorks(_tracks);
    NSString *composer = cue.composer ?: seg.composer;
    _composers = trackComposers(_tracks, composer);
    _albumComposer = commonComposer(_composers, nil);
    _trackIndex = NSNotFound; _seekTarget = -1; _seekGen++;
    [self updateCommands];
}
// The format as shown on the card, in the bar and under the window's title.
- (NSString *)formatLine {
    // Of the current track: an album may have several.
    NSString *brief = [_seg audioBriefAt:_trackIndex < _tracks.count ? _tracks[_trackIndex].start : 0];
    return _atmosMissed ? [brief stringByReplacingOccurrencesOfString:@"Dolby Atmos" withString:@"Atmos not recognized by macOS"] : brief;
}
- (void)updateSubtitle { _win.subtitle = _note ? [NSString stringWithFormat:@"%@ — %@", _note, [self formatLine]] : [self formatLine]; }
// A note that has been read for a while makes room again.
- (void)showNote:(nullable NSString *)note forGood:(BOOL)stays {
    _note = note;
    int gen = ++_noteGen;
    [self updateSubtitle];
    if (!note || stays) return;
    __weak AppDelegate *ws = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        AppDelegate *s = ws;
        if (!s || s->_noteGen != gen) return;
        s->_note = nil;
        [s updateSubtitle];
    });
}
- (void)showCard {
    MediaTrack *t = [self shownTrack];
    NSString *fmt = t ? [NSString stringWithFormat:@"%lu of %lu · %@", (unsigned long)_trackIndex + 1, (unsigned long)_tracks.count, [self formatLine]] : [self formatLine];
    NSString *year = _cue.year ?: _seg.year;
    if (year) fmt = [NSString stringWithFormat:@"%@ · %@", year, fmt];
    NSMutableArray *work = [NSMutableArray array];
    if (t && _works[_trackIndex].length) [work addObject:_works[_trackIndex]];
    if ([self displayComposer]) [work addObject:[self displayComposer]];
    [_card showTitle:t ? [self shortTitle:_trackIndex] : [self displayTitle] work:[work componentsJoinedByString:@" · "] artist:[self displayArtist] album:[self displayAlbum] format:fmt cover:_cover];
}

- (void)toggleFullScreen:(id)s { [_win toggleFullScreen:s]; }

// File ▸ Info: a floating panel with the Segmenter's report (selectable, so it
// can be copied). ⌘I toggles it; it follows whichever file is open.
- (void)showInfo:(id)sender {
    if (!_infoPanel) {
        _infoPanel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 760, 380)
                                                styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable | NSWindowStyleMaskUtilityWindow
                                                  backing:NSBackingStoreBuffered defer:NO];
        _infoPanel.title = @"Info";
        _infoPanel.releasedWhenClosed = NO;
        _infoPanel.hidesOnDeactivate = YES;
        NSView *cv = _infoPanel.contentView;
        const CGFloat bar = 36;
        NSScrollView *sv = [NSTextView scrollableTextView];
        sv.frame = NSMakeRect(0, bar, cv.bounds.size.width, cv.bounds.size.height - bar);
        sv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        _mediaInfoButton = [NSButton buttonWithTitle:@"Full MediaInfo Report" target:self action:@selector(runMediaInfo:)];
        [_mediaInfoButton sizeToFit];
        _mediaInfoButton.frame = NSMakeRect(8, (bar - _mediaInfoButton.frame.size.height) / 2,
                                            _mediaInfoButton.frame.size.width, _mediaInfoButton.frame.size.height);
        _mediaInfoButton.autoresizingMask = NSViewMaxXMargin | NSViewMaxYMargin;
        [cv addSubview:_mediaInfoButton];
        _infoText = sv.documentView;
        _infoText.editable = NO;
        _infoText.textContainerInset = NSMakeSize(8, 8);
        [_infoPanel.contentView addSubview:sv];
        NSRect wf = _win.frame;
        [_infoPanel setFrameTopLeftPoint:NSMakePoint(NSMaxX(wf) + 8, NSMaxY(wf))];
    } else if (sender && _infoPanel.visible) { [_infoPanel orderOut:nil]; return; }
    [self updateInfo];
    [_infoPanel orderFront:nil];
}

// The mediainfo CLI (e.g. Homebrew's), if installed. Apps started from Finder
// don't get the shell's PATH, so look in the usual places.
static NSString *mediaInfoPath(void) {
    for (NSString *p in @[@"/opt/homebrew/bin/mediainfo", @"/usr/local/bin/mediainfo", @"/opt/local/bin/mediainfo"])
        if ([NSFileManager.defaultManager isExecutableFileAtPath:p]) return p;
    return nil;
}

- (void)runMediaInfo:(id)sender {
    NSString *tool = mediaInfoPath();
    if (!tool || !_url || _mediaInfo) return;
    NSURL *url = _url;
    _mediaInfo = @"Running mediainfo…";
    [self updateInfo];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSTask *t = [NSTask new];
        t.executableURL = [NSURL fileURLWithPath:tool];
        t.arguments = @[url.path];
        NSPipe *out = [NSPipe pipe];
        t.standardOutput = out; t.standardError = out;
        NSError *err; NSString *text;
        if ([t launchAndReturnError:&err]) {
            NSData *d = [out.fileHandleForReading readDataToEndOfFile];
            [t waitUntilExit];
            text = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"(output was not UTF-8)";
        } else text = [NSString stringWithFormat:@"Could not run %@: %@", tool, err.localizedDescription];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![url isEqual:self->_url]) return;   // another file was opened meanwhile
            self->_mediaInfo = text;
            [self updateInfo];
        });
    });
}

- (void)updateInfo {
    if (!_infoText) return;
    NSString *tool = mediaInfoPath();
    _mediaInfoButton.hidden = !tool;
    _mediaInfoButton.enabled = _url && !_mediaInfo;
    _mediaInfoButton.toolTip = tool ? [NSString stringWithFormat:@"Runs %@ on this file and adds its report below", tool] : nil;
    NSString *t;
    if (!_seg) t = _url ? [NSString stringWithFormat:@"%@\n\nOpening…", _url.lastPathComponent] : @"No file open.";
    else t = _playerStatus ? [_seg.fileInfo stringByAppendingFormat:@"\nAVPlayer   %@\n", _playerStatus] : _seg.fileInfo;
    if (_seg && _cue) {
        t = [t stringByAppendingFormat:@"\nTracks (%lu, from %@)\n", (unsigned long)_tracks.count, _cue.path.lastPathComponent];
        for (NSUInteger i = 0; i < _tracks.count; i++) {
            NSString *by = _albumComposer || !_composers.count ? @"" : _composers[i];
            t = [t stringByAppendingFormat:@"  %2d  %@  %@%@%@\n", _tracks[i].number, trackClock(_tracks[i].start), _tracks[i].title, by.length ? @" — " : @"", by];
        }
    }
    NSUInteger ours = [t componentsSeparatedByString:@"\n"].count;
    if (_mediaInfo) t = [t stringByAppendingFormat:@"\n──── MediaInfo ────\n\n%@", _mediaInfo];
    // Wrapped lines hang under the value column: 11 characters for "Label      value"
    // lines, 21 for stream lines ("▶ #3  audio     eng  …") and their detail lines,
    // 43 for MediaInfo's "Name                                     : value". The font is monospaced.
    NSFont *font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    CGFloat cw = [@"0" sizeWithAttributes:@{NSFontAttributeName: font}].width;
    NSMutableAttributedString *as = [NSMutableAttributedString new];
    NSUInteger n = 0;
    for (NSString *line in [t componentsSeparatedByString:@"\n"]) {
        BOOL stream = line.length > 3 && ([[line substringWithRange:NSMakeRange(1, 2)] isEqualToString:@" #"] || [line hasPrefix:@"          "]);
        NSRange colon = [line rangeOfString:@" : "];
        NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new];
        ps.headIndent = (n++ >= ours ? (colon.location != NSNotFound ? colon.location + 3 : 0) : stream ? 21 : 11) * cw;
        [as appendAttributedString:[[NSAttributedString alloc] initWithString:[line stringByAppendingString:@"\n"]
            attributes:@{NSFontAttributeName: font, NSParagraphStyleAttributeName: ps, NSForegroundColorAttributeName: NSColor.textColor}]];
    }
    [_infoText.textStorage setAttributedString:as];
}

- (void)fail:(NSString *)msg {
    NSAlert *a = [NSAlert new];
    a.messageText = _openedURL ? [NSString stringWithFormat:@"Cannot play “%@”", _openedURL.lastPathComponent] : @"Cannot play this file";
    a.informativeText = _skipped.count ? [NSString stringWithFormat:@"%@\n\nAlso skipped:\n%@", msg, [_skipped componentsJoinedByString:@"\n"]] : msg ?: @"";
    _alert = a;
    if ([self playerHidden]) [self showPlayer:nil];
    [a beginSheetModalForWindow:_win completionHandler:^(NSModalResponse r) { if (self->_alert == a) self->_alert = nil; }];
}

- (void)openURL:(NSURL *)url {
    if (!url) return;
    [self savePosition];   // of the file being replaced
    _tracking = NO;
    _opening = YES; _ended = NO;
    if (_alert) { [_win endSheet:_alert.window]; _alert = nil; }   // about an earlier item
    _activity = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiated reason:@"Opening the next item"];
    [_player pause];
    if (_player) _volume = _player.volume;
    if (_timeObs) { [_player removeTimeObserver:_timeObs]; _timeObs = nil; }
    for (id o in _playerObs) [NSNotificationCenter.defaultCenter removeObserver:o];
    [_playerObs removeAllObjects];
    _pv.player = nil; _player = nil;
    _card.hidden = YES; _cardBackdrop.hidden = YES;
    _pv.controlsStyle = AVPlayerViewControlsStyleFloating;
    _win.contentResizeIncrements = NSMakeSize(1, 1);   // drop the previous video's aspect-ratio lock
    MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo = nil;
    MPNowPlayingInfoCenter.defaultCenter.playbackState = MPNowPlayingPlaybackStateStopped;
    [_server stop]; _server = nil; _seg = nil;
    [_subs stop]; _subs = nil;
    _subView.cues = @[]; [_subView setNeedsDisplay:YES];
    _url = _openedURL = url;
    int gen = ++_openGen;
    [self setTracksFrom:nil segmenter:nil];
    _cover = nil;
    _playerStatus = nil;
    _mediaInfo = nil;
    [self updateInfo];
    _filmTitle = _filmYear = nil;
    _atmosMissed = NO;
    _note = nil; _noteGen++;
    _win.title = shownName(url.path);
    _win.subtitle = @"Opening…";
    NSString *path = url.path;
    const BOOL rear = hasRearSpeakers([self outputUID]);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *err;
        // A cue sheet opens the audio file it describes; audio opens with the cue sheet beside it.
        BOOL isCue = [path.pathExtension.lowercaseString isEqualToString:@"cue"];
        CueSheet *cue = isCue ? [CueSheet sheetWithPath:path error:&err] : nil;
        NSString *media = cue ? cue.audioPath : path;
        // With a disc image the Segmenter reads the sheet itself: the names are the sheet's, the times the disc's.
        const BOOL image = cue && [SACDisc isImage:media];
        Segmenter *seg = isCue && !cue ? nil : [Segmenter segmenterWithPath:image ? path : media rearSpeakers:rear error:&err];
        if (seg && !isCue) media = seg.mediaPath;   // a folder holding one file plays that file
        if (seg && !isCue && !seg.hasVideo && !seg.isAlbum) cue = [CueSheet sheetBesideAudio:media];
        if (image) cue = nil;
        Subtitles *subs = seg && !seg.isAlbum ? [[Subtitles alloc] initWithPath:media] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_openGen != gen) { [subs stop]; return; }   // another file was opened meanwhile
            if (seg && (!seg.isAlbum || [SACDisc isImage:media])) self->_url = [NSURL fileURLWithPath:media];
            [self setTracksFrom:cue segmenter:seg];
            if (!seg) { [self openFailed:err.localizedDescription]; return; }
            self->_subs = subs;
            [subs selectTrack:[subs autoTrackForAudioLanguage:seg.audioLanguage]];
            [self noteRecent:url];
            [self startWithSegmenter:seg];
        });
    });
}

- (void)startWithSegmenter:(Segmenter *)seg {
    NSError *err;
    HLSServer *srv = [[HLSServer alloc] initWithSegmenter:seg];
    if (![srv start:&err]) { [self openFailed:@"Could not start local HLS server."]; return; }
    _seg = seg; _server = srv;
    _opening = NO;
    if (seg.hasVideo) {
        LibraryAlbum *film = [_library filmAt:_url.path];
        NSString *year;
        _filmTitle = filmTitle(_url.path, NO, &year);
        _filmYear = year;
        if (film) { _filmTitle = film.title; _filmYear = film.year; }
    }
    // The album's name stands over its tracks; a single song goes by its own.
    [self openItem].name = (seg.hasVideo || !_tracks.count ? nil : _cue.title ?: seg.album) ?: [self fileTitle];
    NSString *disc = seg.hasVideo ? nil : discName(_openedURL.path, _tracks.count > 0);
    if (disc) [self openItem].name = [NSString stringWithFormat:@"%@ · %@", [self openItem].name, disc];   // the discs of a set have the same title
    [self updateCommands];
    _hint.hidden = YES;
    _player = [AVPlayer playerWithURL:srv.playlistURL];
    if (_seg.preferredForwardBuffer > 0) _player.currentItem.preferredForwardBufferDuration = _seg.preferredForwardBuffer;
    _player.audioOutputDeviceUniqueID = [self outputUID];
    _player.volume = _volume;
    const char *vol = getenv("PLAYATMOS_VOLUME");   // test hook: quiet automated runs
    if (vol) _player.volume = (float)atof(vol);
    _pv.player = _player;
    [self updateSubtitle];
    [self updateInfo];
    // Subtitles follow the player clock (shifted to the file's own time).
    __weak AppDelegate *wself = self;
    _timeObs = [_player addPeriodicTimeObserverForInterval:CMTimeMake(1, 30) queue:dispatch_get_main_queue() usingBlock:^(CMTime t) {
        AppDelegate *s = wself;
        if (!s) return;
        [s updateTrack];
        if (NSProcessInfo.processInfo.systemUptime - s->_barTime > 0.25) { s->_barTime = NSProcessInfo.processInfo.systemUptime; [s updateBarTime]; }
        if (s->_tracking && s->_player.rate != 0 && CMTimeGetSeconds(t) > 0.5) s->_activity = nil;   // playing keeps the Mac awake
        if (s->_player.rate != 0 && NSProcessInfo.processInfo.systemUptime - s->_lastSave > 10) [s savePosition];
        if (!s->_subs) return;
        NSArray *cues = [s->_subs cuesAt:CMTimeGetSeconds(t) + s->_seg.timeOrigin];
        NSRect vr = [s->_subView convertRect:s->_pv.videoBounds fromView:s->_pv];
        if (![cues isEqualToArray:s->_subView.cues] || !NSEqualRects(vr, s->_subView.videoRect)) {
            s->_subView.cues = cues; s->_subView.videoRect = vr; [s->_subView setNeedsDisplay:YES];
        }
    }];
    os_log(OS_LOG_DEFAULT, "PlayAtmos: video %{public}s; audio %{public}s; %lu segments", seg.videoSummary.UTF8String, seg.audioSummary.UTF8String, (unsigned long)seg.segmentCount);

    __weak AppDelegate *ws = self;
    AVPlayerItem *it = _player.currentItem;
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [_playerObs addObject:[nc addObserverForName:AVPlayerItemFailedToPlayToEndTimeNotification object:it queue:NSOperationQueue.mainQueue
                                      usingBlock:^(NSNotification *n) { [ws fail:[ws playbackProblem:n.userInfo[AVPlayerItemFailedToPlayToEndTimeErrorKey]] ?: @"Playback failed."]; }]];
    [_playerObs addObject:[nc addObserverForName:AVPlayerItemDidPlayToEndTimeNotification object:it queue:NSOperationQueue.mainQueue
                                      usingBlock:^(NSNotification *n) { [ws itemEnded]; }]];
    // Keep Now Playing's clock in step: play/pause and seeks.
    [_playerObs addObject:[nc addObserverForName:AVPlayerRateDidChangeNotification object:_player queue:NSOperationQueue.mainQueue
                                      usingBlock:^(NSNotification *n) { [ws rateChanged]; }]];
    [_playerObs addObject:[nc addObserverForName:AVPlayerItemTimeJumpedNotification object:it queue:NSOperationQueue.mainQueue
                                      usingBlock:^(NSNotification *n) { [ws updateNowPlayingTime]; }]];
    [self waitForReady:it];
}

// Poll item status (simple; avoids KVO boilerplate), then report what AVPlayer
// recognized and fit the window to the video's aspect ratio.
- (void)waitForReady:(AVPlayerItem *)it {
    if (it != _player.currentItem) return;
    if (it.status == AVPlayerItemStatusUnknown) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [self waitForReady:it]; });
        return;
    }
    if (it.status == AVPlayerItemStatusFailed) { [self openFailed:[self playbackProblem:it.error] ?: @"AVPlayer could not open the stream."]; return; }
    BOOL joc = NO;
    for (AVPlayerItemTrack *t in it.tracks)
        for (id fd in t.assetTrack.formatDescriptions) {
            size_t n = 0;
            const AudioFormatListItem *fl = CMAudioFormatDescriptionGetFormatList((__bridge CMAudioFormatDescriptionRef)fd, &n);
            for (size_t i = 0; fl && i < n / sizeof *fl; i++) if (fl[i].mASBD.mFormatID == 'ec+3') joc = YES;
        }
    _atmosMissed = _seg.atmosPassthrough && !joc;
    [self updateSubtitle];
    os_log(OS_LOG_DEFAULT, "PlayAtmos: ready: %{public}s%{public}s", _seg.audioSummary.UTF8String,
           !_seg.atmosPassthrough ? "" : joc ? " — Atmos recognized by AVPlayer" : " — WARNING: AVPlayer did not report Atmos");
    _playerStatus = !_seg.atmosPassthrough ? @"ready"
                  : joc ? @"ready, Atmos (E-AC-3 JOC) recognized" : @"ready, but did NOT report Atmos";
    [self updateInfo];
    [self updateTrack];
    _cover = _seg.coverArt ? [[NSImage alloc] initWithData:_seg.coverArt] : nil;
    [self showNowPlaying];
    BOOL paused = _restored || (_seg.hasVideo && _playerClosed);
    if (_seg.hasVideo && !paused && [self playerHidden]) [self showPlayer:nil];   // from the queue
    CGSize ps = it.presentationSize;
    if (!_seg.hasVideo) {
        [self showCard];
        _card.hidden = NO; _cardBackdrop.hidden = NO;
        _card.toolTip = _url.lastPathComponent;
        _pv.controlsStyle = AVPlayerViewControlsStyleInline;   // a bar along the bottom, not a panel over the card
        BOOL first = !_musicLayout;   // from one album to the next the window keeps its size
        _musicLayout = YES;
        if (first) {
            _listShown = _showList && [self hasList];   // sized below, in one step
            [self refreshList];
            [self layoutContent];
        }
        if (first && !(_win.styleMask & NSWindowStyleMaskFullScreen)) {
            // Compact window, kept centered where it was.
            NSRect old = _win.frame;
            NSRect fr = [_win frameRectForContentRect:NSMakeRect(0, 0, 560, kCardHeight + (_listShown ? [self listHeight] : 0))];
            fr.origin = NSMakePoint(NSMidX(old) - fr.size.width / 2, NSMidY(old) - fr.size.height / 2);
            [_win setFrame:[_win constrainFrameRect:fr toScreen:_win.screen ?: NSScreen.mainScreen] display:YES animate:_win.visible];
            _autoHeight = _win.contentView.frame.size.height;
        }
    } else if (_musicLayout) {
        _musicLayout = NO;
        [self updateLayout];
    }
    if (_seg.hasVideo && ps.width > 0 && ps.height > 0 && !(_win.styleMask & NSWindowStyleMaskFullScreen)) {
        NSRect vis = (_win.screen ?: NSScreen.mainScreen).visibleFrame;
        CGFloat w = MIN(ps.width, vis.size.width * 0.8), h = w * ps.height / ps.width;
        if (h > vis.size.height * 0.8) { h = vis.size.height * 0.8; w = h * ps.width / ps.height; }
        NSRect fr = [_win frameRectForContentRect:NSMakeRect(0, 0, w, h)];
        fr.origin = NSMakePoint(NSMidX(vis) - fr.size.width / 2, NSMidY(vis) - fr.size.height / 2);
        [_win setFrame:fr display:YES animate:_win.visible];
        _win.contentAspectRatio = ps;
    }
    // Test hooks (automated checks without screen recording):
    //   PLAYATMOS_SEEK=<sec>      start playback there
    //   PLAYATMOS_QUIT=<sec>      quit normally that long after playback starts
    //   PLAYATMOS_PREFS=<suite>   see openPrefs
    //   PLAYATMOS_TRACK=<n>       jump to the n-th track or chapter
    //   PLAYATMOS_SNAPSHOT=<png>  3 s after start, render the subtitle overlay to a PNG
    //   PLAYATMOS_STRESS=<n>      n steps 0.7 s apart (random seeks, skips, subtitle-track
    //                             switches, one reopen halfway), then quit: for sanitizer runs
    const char *seek = getenv("PLAYATMOS_SEEK"), *snap = getenv("PLAYATMOS_SNAPSHOT");
    double resume = seek || _startTrack || getenv("PLAYATMOS_TRACK") ? 0 : _restored ? [self lastPosition] : [self savedPosition];
    NSMutableArray *notes = [NSMutableArray array];
    if (_skipped.count) [notes addObject:[@"Skipped " stringByAppendingString:[_skipped componentsJoinedByString:@"; "]]];
    if (resume > 0) {
        [self seekTo:resume];
        [notes addObject:[NSString stringWithFormat:@"%@ at %@", _restored ? @"Paused" : @"Resumed", trackClock(resume)]];
        os_log(OS_LOG_DEFAULT, "PlayAtmos: resumed at %.1f", resume);
    }
    [self showNote:notes.count ? [notes componentsJoinedByString:@" — "] : nil forGood:_restored];
    if (seek) [_player seekToTime:CMTimeMakeWithSeconds(atof(seek), 600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
    if (_startTrack) [self goToTrack:_startTrack];
    if (getenv("PLAYATMOS_TRACK")) [self goToTrack:(NSUInteger)MAX(1, atoi(getenv("PLAYATMOS_TRACK"))) - 1];
    if (snap) {
        NSString *path = @(snap);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            SubtitleView *v = self->_subView;
            NSView *ov = self->_pv.contentOverlayView;
            NSBitmapImageRep *rep = [ov bitmapImageRepForCachingDisplayInRect:ov.bounds];
            [ov cacheDisplayInRect:ov.bounds toBitmapImageRep:rep];
            [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:path atomically:YES];
            // The whole content view too (audio card included), as <name>-window.png; AVKit's controls render as blank shapes.
            NSView *cv = self->_win.contentView;
            NSBitmapImageRep *wr = [cv bitmapImageRepForCachingDisplayInRect:cv.bounds];
            [cv cacheDisplayInRect:cv.bounds toBitmapImageRep:wr];
            [[wr representationUsingType:NSBitmapImageFileTypePNG properties:@{}]
                writeToFile:[path.stringByDeletingPathExtension stringByAppendingString:@"-window.png"] atomically:YES];
            NSMutableArray *texts = [NSMutableArray array];
            for (SubtitleCue *c in v.cues) [texts addObject:c.text ?: @"<image>"];
            os_log(OS_LOG_DEFAULT, "PlayAtmos: snapshot window=%{public}s card=%{public}s",
                   NSStringFromRect(self->_win.frame).UTF8String, self->_card.hidden ? "hidden" : "shown");
            [self menuNeedsUpdate:self->_trackMenu];
            os_log(OS_LOG_DEFAULT, "PlayAtmos: snapshot tracks: %{public}s", [[self->_trackMenu.itemArray valueForKey:@"title"] componentsJoinedByString:@" | "].UTF8String);
            os_log(OS_LOG_DEFAULT, "PlayAtmos: snapshot t=%.3f track=%{public}s videoRect=%{public}s overlay=%{public}s cues=%{public}s",
                   CMTimeGetSeconds(self->_player.currentTime), self->_subs.selectedTrack.label.UTF8String ?: "off",
                   NSStringFromRect(self->_subView.videoRect).UTF8String, NSStringFromRect(v.bounds).UTF8String,
                   [texts componentsJoinedByString:@" | "].UTF8String);
        });
    }
    if (!_seg.hasVideo) _playerClosed = NO;
    [self updateBar];
    [self layoutContent];
    if (paused) _activity = nil;   // stays paused: the Mac may sleep
    else [_player play];
    _tracking = YES;
    [self saveLast];
    if (getenv("PLAYATMOS_QUIT"))
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(atof(getenv("PLAYATMOS_QUIT")) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [NSApp terminate:nil]; });
    os_log(OS_LOG_DEFAULT, "PlayAtmos: output device %{public}s", _player.audioOutputDeviceUniqueID.UTF8String ?: "system default");
    if (!_stressStarted && getenv("PLAYATMOS_STRESS")) {
        _stressStarted = YES;
        _stressLeft = atoi(getenv("PLAYATMOS_STRESS"));
        [self stressStep:_stressLeft];
    }
}

// --- Now Playing and media keys ----------------------------------------------
// Registers with the system so the keyboard's play/pause key, Control Center and
// the menu-bar Now Playing widget control the player even when it isn't in front.
// Untagged files: take "Artist - Title" from the filename, dropping release details
// such as "(DDP BD 1536 5.1.4)" or "[24-96]" and a channel suffix like ".5.1.4".
static NSArray<NSString *> *namesFromFilename(NSURL *url) {
    NSString *n = url.lastPathComponent.stringByDeletingPathExtension ?: @"";
    NSRegularExpression *tail = [NSRegularExpression regularExpressionWithPattern:
        @"(\\s*(\\([^()]*\\)|\\[[^\\[\\]]*\\])|\\.\\d\\.\\d(\\.\\d)?)\\s*$" options:0 error:nil];
    for (;;) {
        NSTextCheckingResult *m = [tail firstMatchInString:n options:0 range:NSMakeRange(0, n.length)];
        if (!m || m.range.location == 0) break;
        n = [n substringToIndex:m.range.location];
    }
    NSRange dash = [n rangeOfString:@" - "];
    if (dash.location == NSNotFound || dash.location == 0 || NSMaxRange(dash) >= n.length) return @[n];
    return @[[n substringFromIndex:NSMaxRange(dash)], [n substringToIndex:dash.location]];
}

- (NSString *)displayTitle { return [self shownTrack].title ?: [self fileTitle]; }

- (NSString *)fileTitle {
    if (_filmTitle) return _filmTitle;
    if (_seg.title) return _seg.title;
    NSString *t = namesFromFilename(_url).firstObject;
    return t.length ? t : _url.lastPathComponent ?: @"PlayAtmos";
}

- (nullable NSString *)displayAlbum {
    if (![self shownTrack]) return _seg.album;
    return _cue.title ?: _seg.album ?: [self fileTitle];
}

- (nullable NSString *)displayArtist {
    if ([self shownTrack] && ([self shownTrack].performer ?: _cue.performer)) return [self shownTrack].performer ?: _cue.performer;
    if (_seg.artist || _seg.title || _seg.hasVideo) return [self shownTrack] ? _seg.albumArtist : _seg.artist;   // tagged files: trust the tags
    NSArray *n = namesFromFilename(_url);
    return n.count > 1 ? n[1] : nil;
}

// Of what plays now; never a list of names that belongs to the whole album.
- (nullable NSString *)displayComposer {
    if (_seg.hasVideo) return nil;
    NSString *c = !_tracks.count ? composerNames(_seg.composer) : [self shownTrack] && _composers.count ? _composers[_trackIndex] : nil;
    return c.length && ![c isEqualToString:[self displayArtist] ?: @""] ? c : nil;
}

- (void)setupRemoteCommands {
    MPRemoteCommandCenter *cc = MPRemoteCommandCenter.sharedCommandCenter;
    __weak AppDelegate *ws = self;
    // Handlers may arrive off the main thread; act on main and report success.
    MPRemoteCommandHandlerStatus (^onMain)(void (^)(AppDelegate *)) = ^MPRemoteCommandHandlerStatus(void (^b)(AppDelegate *)) {
        dispatch_async(dispatch_get_main_queue(), ^{ AppDelegate *s = ws; if (s && s->_player) b(s); });
        return MPRemoteCommandHandlerStatusSuccess;
    };
    [cc.playCommand addTargetWithHandler:^(MPRemoteCommandEvent *e) { return onMain(^(AppDelegate *s) { [s resume]; }); }];
    [cc.pauseCommand addTargetWithHandler:^(MPRemoteCommandEvent *e) { return onMain(^(AppDelegate *s) { [s->_player pause]; }); }];
    [cc.togglePlayPauseCommand addTargetWithHandler:^(MPRemoteCommandEvent *e) { return onMain(^(AppDelegate *s) { [s togglePlay:nil]; }); }];
    cc.skipForwardCommand.preferredIntervals = @[@10];
    cc.skipBackwardCommand.preferredIntervals = @[@10];
    [cc.skipForwardCommand addTargetWithHandler:^(MPRemoteCommandEvent *e) { return onMain(^(AppDelegate *s) { [s skipBy:10]; }); }];
    [cc.skipBackwardCommand addTargetWithHandler:^(MPRemoteCommandEvent *e) { return onMain(^(AppDelegate *s) { [s skipBy:-10]; }); }];
    [cc.changePlaybackPositionCommand addTargetWithHandler:^(MPRemoteCommandEvent *e) {
        double t = ((MPChangePlaybackPositionCommandEvent *)e).positionTime;
        return onMain(^(AppDelegate *s) { [s->_player seekToTime:CMTimeMakeWithSeconds(t + [s shownTrack].start, 600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero]; });
    }];
    [cc.nextTrackCommand addTargetWithHandler:^(MPRemoteCommandEvent *e) { return onMain(^(AppDelegate *s) { [s nextTrack:nil]; }); }];
    [cc.previousTrackCommand addTargetWithHandler:^(MPRemoteCommandEvent *e) { return onMain(^(AppDelegate *s) { [s previousTrack:nil]; }); }];
    cc.nextTrackCommand.enabled = NO;      // until a file with tracks is open (setTracksFrom:)
    cc.previousTrackCommand.enabled = NO;
}

- (void)showNowPlaying {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[MPMediaItemPropertyTitle] = [self displayTitle];
    if ([self displayArtist]) d[MPMediaItemPropertyArtist] = [self displayArtist];
    if ([self displayAlbum]) d[MPMediaItemPropertyAlbumTitle] = [self displayAlbum];
    if ([self displayComposer]) d[MPMediaItemPropertyComposer] = [self displayComposer];
    // With tracks, Now Playing's clock runs over the current track, not the whole file.
    MediaTrack *tr = [self shownTrack];
    double end = tr && _trackIndex + 1 < _tracks.count ? _tracks[_trackIndex + 1].start : _seg.duration;
    d[MPMediaItemPropertyPlaybackDuration] = @(end - tr.start);
    if (tr) {
        d[MPMediaItemPropertyAlbumTrackNumber] = @(_trackIndex + 1);
        d[MPMediaItemPropertyAlbumTrackCount] = @(_tracks.count);
    }
    d[MPNowPlayingInfoPropertyMediaType] = @(_seg.hasVideo ? MPNowPlayingInfoMediaTypeVideo : MPNowPlayingInfoMediaTypeAudio);
    NSImage *cover = _cover;
    if (cover) d[MPMediaItemPropertyArtwork] = [[MPMediaItemArtwork alloc] initWithBoundsSize:cover.size
                                                                               requestHandler:^NSImage *(CGSize sz) { return cover; }];
    MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo = d;
    [self updateNowPlayingTime];
}

- (void)rateChanged {
    if (_player.rate != 0 && _restored) {
        _restored = NO;
        if (_note) [self showNote:[_note stringByReplacingOccurrencesOfString:@"Paused at " withString:@"Resumed at "] forGood:NO];
    }
    [self updateNowPlayingTime];
    [self updateBarTime];
}

- (void)updateNowPlayingTime {
    MPNowPlayingInfoCenter *c = MPNowPlayingInfoCenter.defaultCenter;
    if (!_player || !c.nowPlayingInfo) return;
    NSMutableDictionary *d = [c.nowPlayingInfo mutableCopy];
    d[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @(MAX(0, [self position] - [self shownTrack].start));
    d[MPNowPlayingInfoPropertyPlaybackRate] = @(_player.rate);
    c.nowPlayingInfo = d;
    c.playbackState = _player.rate != 0 ? MPNowPlayingPlaybackStatePlaying : MPNowPlayingPlaybackStatePaused;
}

- (void)stressStep:(int)total {
    if (_stressLeft-- <= 0) {
        os_log(OS_LOG_DEFAULT, "PlayAtmos: stress done");
        [NSApp terminate:nil];
        return;
    }
    int step = total - _stressLeft;
    if (step == total / 2) {
        [self openURL:_openedURL];   // tear down server/segmenter/subtitles mid-playback and start again
    } else if (_player && _seg) {
        switch (arc4random_uniform(5)) {
            case 0: [self skipBy:arc4random_uniform(2) ? 10 : -10]; break;
            case 2: arc4random_uniform(3) ? [self nextTrack:nil] : [self previousTrack:nil]; break;
            case 1: {
                NSArray *tr = _subs.tracks;
                NSUInteger k = arc4random_uniform((uint32_t)tr.count + 1);
                [_subs selectTrack:k < tr.count ? tr[k] : nil];
                break;
            }
            default: {
                double t = arc4random_uniform(1000) / 1000.0 * MAX(_seg.duration - 10, 1);
                [_player seekToTime:CMTimeMakeWithSeconds(t, 600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
            }
        }
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 700 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [self stressStep:total]; });
}
@end

int main(int argc, const char **argv) {
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        app.activationPolicy = NSApplicationActivationPolicyRegular;
        AppDelegate *d = [AppDelegate new];
        app.delegate = d;
        [app run];
    }
    return 0;
}
