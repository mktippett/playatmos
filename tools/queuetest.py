#!/usr/bin/env python3
"""Checks the queue, the track list, the year, "last played at launch" and the library window in the real app.

  tools/queuetest.py [-v] [--no-tsan] [--only <case>] [--main <main.m>]
  tools/queuetest.py --shots <folder>

Builds a scratch copy of the app whose main.m gets one addition: it performs the actions in
QUEUETEST at set times and logs the app's state after each. The copy plays short made-up files
at volume 0, several launches at once, so windows come and go for about half a minute. One case
runs with Thread Sanitizer. The project's build and the user's settings are not touched.
--main tests another version of main.m (to see that the checks can fail). -v prints every state.
--shots checks nothing: it draws the windows, with the made-up media, to PNGs in <folder>, to look at after
a change of layout (the system's playback controls come out blank).

Not covered: clicks, keys, drag and drop, full screen, and what reaches the speakers.
Exit status 1 if a check fails. Needs ffmpeg and what build.sh needs.
"""
import argparse, json, os, re, shutil, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ANCHOR = '    if (_pendingOpen) { [self playURLs'
HOOK_IMPORT = '#import "AlbumPage.h"\n#import "VersionList.h"\n#import <objc/runtime.h>\n@interface NSObject (QueueTest)\n- (NSRect)rectOf:(id)link;\n@end\n'
HOOK = r'''
    for (NSDictionary *c in [NSJSONSerialization JSONObjectWithData:[@(getenv("QUEUETEST") ?: "[]") dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)([c[@"at"] doubleValue] * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            NSString *k = c[@"do"];
            NSMutableArray *u = [NSMutableArray array];
            for (id a in c[@"args"]) if ([a isKindOfClass:NSString.class] && [a length]) [u addObject:[NSURL fileURLWithPath:a]];
            if ([k isEqual:@"play"]) [self playURLs:u];
            if ([k isEqual:@"add"]) [self queueURLs:u];
            // The open panel: from a timer, since the main queue would stand still behind a panel opened from here.
            if ([k isEqual:@"ask"]) [self performSelector:[c[@"args"][0] isEqual:@"add"] ? @selector(addToQueue:) : @selector(openDocument:) withObject:nil afterDelay:0];
            if ([k isEqual:@"choose"]) {   // code may not press its button, nor select in it: end it, with this as the choice
                static NSArray *chosen; chosen = u;
                method_setImplementation(class_getInstanceMethod(NSOpenPanel.class, @selector(URLs)), imp_implementationWithBlock(^(id p) { return chosen; }));
                [NSApp stopModalWithCode:u.count ? NSModalResponseOK : NSModalResponseCancel]; }
            if ([k isEqual:@"problems"]) [(NSButton *)[_library valueForKey:@"_problems"] performClick:nil];
            if ([k isEqual:@"snaplist"]) { NSView *v = ((NSPopover *)[_library valueForKey:[c[@"args"] count] > 1 ? c[@"args"][1] : @"_problemList"]).contentViewController.view; NSBitmapImageRep *r = [v bitmapImageRepForCachingDisplayInRect:v.bounds];
                [v cacheDisplayInRect:v.bounds toBitmapImageRep:r];
                NSImage *im = [NSImage imageWithSize:v.bounds.size flipped:NO drawingHandler:^BOOL(NSRect b) { [[NSColor colorWithWhite:0.15 alpha:1] setFill]; NSRectFill(b); return [r drawInRect:b fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:NO hints:nil]; }];
                [im.TIFFRepresentation writeToFile:c[@"args"][0] atomically:YES]; }   // on dark gray: it has no background of its own
            if ([k isEqual:@"next"]) [self nextTrack:nil];
            if ([k isEqual:@"prev"]) [self previousTrack:nil];
            if ([k isEqual:@"clear"]) [self clearUpcoming:nil];
            if ([k isEqual:@"list"]) [self toggleList:nil];
            if ([k isEqual:@"toggle"]) [self togglePlay:nil];
            if ([k isEqual:@"row"]) [self playRow:[self listRows][[c[@"args"][0] unsignedIntegerValue]] andPlay:YES];
            if ([k isEqual:@"library"]) { [self showLibrary:nil]; for (NSURL *f in u) [[_library valueForKey:@"_lib"] addRoot:f.path]; }
            if ([k isEqual:@"look"]) [_library performSelector:@selector(rescan:) withObject:nil];
            if ([k isEqual:@"bring"]) [NSFileManager.defaultManager copyItemAtURL:u[0] toURL:u[1] error:nil];   // something new in a folder
            if ([k isEqual:@"section"]) { NSSegmentedControl *g = [_library valueForKey:@"_section"]; g.selectedSegment = [c[@"args"][0] integerValue]; [_library performSelector:@selector(sectionChanged:) withObject:nil]; }
            if ([k isEqual:@"search"]) { ((NSSearchField *)[_library valueForKey:@"_search"]).stringValue = c[@"args"][0]; [_library performSelector:@selector(refresh)]; }
            if ([k isEqual:@"type"]) [(NSTextView *)_library.window.firstResponder insertText:c[@"args"][0] replacementRange:NSMakeRange(NSNotFound, 0)];
            if ([k isEqual:@"open"]) { NSMutableArray *a = [NSMutableArray array];
                for (NSString *p in [(LibraryAlbum *)[[_library valueForKey:@"_shown"] objectAtIndex:[c[@"args"][0] unsignedIntegerValue]] paths]) [a addObject:[NSURL fileURLWithPath:p]];
                _library.onPlay(a, [c[@"args"][1] boolValue], [[_library valueForKey:@"_section"] selectedSegment] == 1); }
            if ([k isEqual:@"bar"]) { PlayerBar *b = _library.bar; void (^h)(void) = [@{@"play": b.onPlayPause, @"next": b.onNext, @"prev": b.onPrevious, @"open": b.onOpen} objectForKey:c[@"args"][0]]; h(); }
            if ([k isEqual:@"queue"]) [(NSButton *)[_library.bar valueForKey:@"_open"] performClick:nil];
            if ([k isEqual:@"qrow"] || [k isEqual:@"qclear"]) { TrackListView *l = (TrackListView *)((NSPopover *)[_library valueForKey:@"_queueList"]).contentViewController.view;
                if ([k isEqual:@"qclear"]) l.onClear(); else l.onPlay(l.rows[[c[@"args"][0] unsignedIntegerValue]]); }
            if ([k isEqual:@"resize"]) [_library.window setContentSize:NSMakeSize([c[@"args"][0] doubleValue], [c[@"args"][1] doubleValue])];
            if ([k isEqual:@"edit"])   // the Edit menu's command for ⌘ and this key; given to the window itself, since only the front app has a key window
                for (NSMenuItem *m in [[NSApp.mainMenu.itemArray filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"submenu.title == 'Edit'"]].firstObject submenu].itemArray)
                    if ([m.keyEquivalent isEqual:c[@"args"][0]]) [_library.window.firstResponder tryToPerform:m.action with:m];
            if ([k isEqual:@"refresh"]) [_library performSelector:@selector(refresh)];
            if ([k isEqual:@"page"]) { NSInteger n = [c[@"args"][0] integerValue];
                if (n < 0) [_library performSelector:@selector(closePage)]; else [_library performSelector:@selector(showPage:) withObject:[NSIndexPath indexPathForItem:n inSection:0]]; }
            if ([k isEqual:@"pick"]) { NSTableView *v = (NSTableView *)((AlbumPage *)[_library valueForKey:@"_page"]).keyView; NSInteger r = [c[@"args"][0] integerValue];   // a row of the page, as the arrow keys do
                [v selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)r] byExtendingSelection:NO]; [v scrollRowToVisible:r]; }
            if ([k isEqual:@"booklet"]) {   // "press": the page's button; "menu": an album's right-click menu, a moment later. Opening is only recorded
                static dispatch_once_t once;
                dispatch_once(&once, ^{ method_setImplementation(class_getInstanceMethod(NSClassFromString(@"LibraryWindow"), NSSelectorFromString(@"openBooklet:")),
                    imp_implementationWithBlock(^(id w, NSMenuItem *i) { [NSUserDefaults.standardUserDefaults setVolatileDomain:@{ @"booklet": [i.representedObject lastPathComponent] } forName:@"booklets"]; })); });
                if ([c[@"args"][0] isEqual:@"press"]) [(NSButton *)[[_library valueForKey:@"_page"] valueForKey:@"_bookletButton"] performClick:nil];
                else { NSMenu *m = [_library performSelector:@selector(menuForAlbum:) withObject:[NSIndexPath indexPathForItem:[c[@"args"][1] integerValue] inSection:0]];
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{ NSMenuItem *i = m.itemArray.lastObject;
                        NSArray *n = i.submenu ? [i.submenu.itemArray valueForKey:@"title"] : @[];
                        [NSUserDefaults.standardUserDefaults setVolatileDomain:@{ @"booklet": [[@[i.title] arrayByAddingObjectsFromArray:n] componentsJoinedByString:@"|"] } forName:@"booklets"]; }); } }
            if ([k isEqual:@"reveal"]) {   // the File menu's command, or with an argument the menu of the page's cover; only recorded, the Finder stays out of it
                static dispatch_once_t first;
                dispatch_once(&first, ^{ method_setImplementation(class_getInstanceMethod(NSClassFromString(@"LibraryWindow"), NSSelectorFromString(@"reveal:")),
                    imp_implementationWithBlock(^(id w, LibraryAlbum *a) { [NSUserDefaults.standardUserDefaults setVolatileDomain:@{ @"path": a.title ?: @"none" } forName:@"revealed"]; })); });
                [NSUserDefaults.standardUserDefaults setVolatileDomain:@{} forName:@"revealed"];
                NSMenu *m = [[NSApp.mainMenu.itemArray filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"submenu.title == 'File'"]].firstObject submenu];
                if ([c[@"args"] count]) {
                    AlbumPage *p = [_library valueForKey:@"_page"]; NSView *v = [p valueForKey:@"_cover"]; [_library.window layoutIfNeeded];
                    NSPoint at = [v convertPoint:NSMakePoint(NSMidX(v.bounds), NSMidY(v.bounds)) toView:nil];
                    NSEvent *e = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:at modifierFlags:0 timestamp:0 windowNumber:_library.window.windowNumber context:nil eventNumber:0 clickCount:1 pressure:1];
                    m = [v menuForEvent:e] ?: [p menuForEvent:e]; }
                NSMenuItem *i = [m itemWithTitle:@"Show in Finder"];
                if (i) [NSApp sendAction:i.action to:i.target ?: self from:i]; }
            if ([k isEqual:@"versions"]) [(NSButton *)[[_library valueForKey:@"_page"] valueForKey:@"_versionsButton"] performClick:nil];
            if ([k isEqual:@"vpress"]) {   // the button in a row of the list; args: row, its title
                NSTableView *v = [((NSPopover *)[_library valueForKey:@"_versionList"]).contentViewController valueForKey:@"_table"];
                NSMutableArray *look = [NSMutableArray arrayWithObject:[v viewAtColumn:0 row:[c[@"args"][0] integerValue] makeIfNecessary:YES]];
                for (NSUInteger i = 0; i < look.count; i++) { NSView *x = look[i]; [look addObjectsFromArray:x.subviews];
                    if ([x isKindOfClass:NSButton.class] && !x.hidden && [((NSButton *)x).title isEqual:c[@"args"][1]]) { [(NSButton *)x performClick:nil]; break; } } }
            if ([k isEqual:@"version"]) {   // args: row of the list, and an entry of its menu (none: a click on the row)
                VersionList *l = (VersionList *)((NSPopover *)[_library valueForKey:@"_versionList"]).contentViewController; NSInteger r = [c[@"args"][0] integerValue];
                if ([c[@"args"] count] < 2) l.onShow([[l valueForKey:@"_versions"] objectAtIndex:(NSUInteger)r]);
                else { NSMenu *m = [l menuFor:r]; NSInteger i = [m indexOfItemWithTitle:c[@"args"][1]]; if (i >= 0 && [m itemAtIndex:i].enabled) [m performActionForItemAtIndex:i]; } }
            if ([k isEqual:@"track"]) ((AlbumPage *)[_library valueForKey:@"_page"]).onTrack([c[@"args"][0] unsignedIntegerValue], [c[@"args"][1] unsignedIntegerValue]);
            if ([k isEqual:@"click"]) {   // the mouse, on the middle of an album; args: album, times
                NSCollectionView *g = [_library valueForKey:@"_grid"]; [_library.window makeKeyAndOrderFront:nil]; [g layoutSubtreeIfNeeded];
                NSRect f = [g layoutAttributesForItemAtIndexPath:[NSIndexPath indexPathForItem:[c[@"args"][0] integerValue] inSection:0]].frame;
                NSPoint at = [g convertPoint:NSMakePoint(NSMidX(f), NSMinY(f) + 20) toView:nil];
                for (int i = 1; i <= [c[@"args"][1] intValue]; i++) for (int up = 1; up >= 0; up--) {   // the release is queued first: the grid waits for it
                    NSEvent *ev = [NSEvent mouseEventWithType:up ? NSEventTypeLeftMouseUp : NSEventTypeLeftMouseDown location:at modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime
                        windowNumber:_library.window.windowNumber context:nil eventNumber:0 clickCount:i pressure:up ? 0 : 1];
                    if (up) [NSApp postEvent:ev atStart:YES]; else [NSApp sendEvent:ev];
                } }
            if ([k isEqual:@"name"]) {   // the mouse, on a name in the page's artist; args: which, times, 1 for the year and labels instead, 2 for the composer
                NSView *v = [[_library valueForKey:@"_page"] valueForKey:[c[@"args"] count] < 3 ? @"_artist" : [c[@"args"][2] intValue] == 1 ? @"_facts" : @"_composer"]; [_library.window makeKeyAndOrderFront:nil]; [_library.window layoutIfNeeded];
                NSRect f = [(id)v rectOf:[[v valueForKey:@"_links"] objectAtIndex:[c[@"args"][0] unsignedIntegerValue]]];
                NSPoint at = [v convertPoint:NSMakePoint(NSMidX(f), NSMidY(f)) toView:nil];
                NSEvent *(^mouse)(BOOL, int) = ^(BOOL up, int n) { return [NSEvent mouseEventWithType:up ? NSEventTypeLeftMouseUp : NSEventTypeLeftMouseDown location:at modifierFlags:0
                    timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:_library.window.windowNumber context:nil eventNumber:0 clickCount:n pressure:up ? 0 : 1]; };
                [NSApp sendEvent:mouse(NO, 1)]; [NSApp sendEvent:mouse(YES, 1)];
                if ([c[@"args"][1] intValue] > 1) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 10), dispatch_get_main_queue(), ^{   // when the grid has been drawn
                    [NSApp postEvent:mouse(YES, 2) atStart:YES]; [NSApp sendEvent:mouse(NO, 2)]; });   // the grid waits for the release
            }
            if ([k isEqual:@"rowname"]) {   // the mouse, in a row of the page's list; args: row, which name (-1: just after the note, -2: on the title), times
                NSTableView *v = (NSTableView *)((AlbumPage *)[_library valueForKey:@"_page"]).keyView; NSInteger r = [c[@"args"][0] integerValue], n = [c[@"args"][1] integerValue];
                [_library.window makeKeyAndOrderFront:nil]; [_library.window layoutIfNeeded];
                NSView *cell = [v viewAtColumn:0 row:r makeIfNecessary:YES], *line = nil; [cell layoutSubtreeIfNeeded];
                for (NSView *x in cell.subviews) if ([x isKindOfClass:NSClassFromString(@"LinkLine")]) line = x;
                NSRect f = n >= 0 ? [(id)line rectOf:[[line valueForKey:@"_links"] objectAtIndex:(NSUInteger)n]] : NSZeroRect;
                NSPoint at = n >= 0 ? [line convertPoint:NSMakePoint(NSMidX(f), NSMidY(f)) toView:nil] : [cell convertPoint:NSMakePoint(n == -1 ? NSMaxX(line.frame) + 10 : 55, NSMidY(cell.bounds)) toView:nil];
                if (n < 0 || line) for (int i = 1; i <= [c[@"args"][2] intValue]; i++) for (int up = 1; up >= 0; up--) {   // the table waits for the release, a name gets it afterwards
                    NSEvent *ev = [NSEvent mouseEventWithType:up ? NSEventTypeLeftMouseUp : NSEventTypeLeftMouseDown location:at modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime
                        windowNumber:_library.window.windowNumber context:nil eventNumber:0 clickCount:i pressure:up ? 0 : 1];
                    if (up) [NSApp postEvent:ev atStart:YES]; else [NSApp sendEvent:ev];
                } }
            if ([k isEqual:@"namehold"]) {   // the page is filled again between press and release, as during a scan
                NSView *v = [[_library valueForKey:@"_page"] valueForKey:@"_artist"]; [_library.window layoutIfNeeded];
                NSRect f = [(id)v rectOf:[[v valueForKey:@"_links"] objectAtIndex:0]];
                NSEvent *(^mouse)(NSEventType) = ^(NSEventType y) { return [NSEvent mouseEventWithType:y location:[v convertPoint:NSMakePoint(NSMidX(f), NSMidY(f)) toView:nil] modifierFlags:0
                    timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:_library.window.windowNumber context:nil eventNumber:0 clickCount:1 pressure:1]; };
                [v mouseDown:mouse(NSEventTypeLeftMouseDown)]; [_library performSelector:@selector(refresh)]; [v mouseUp:mouse(NSEventTypeLeftMouseUp)]; }
            if ([k isEqual:@"rownamehold"]) {   // the same in the page's list; args: row, which name, whether to refresh, whether to let go beside it. From timers, since the table waits for the release itself
                NSTableView *v = (NSTableView *)((AlbumPage *)[_library valueForKey:@"_page"]).keyView; [_library.window makeKeyAndOrderFront:nil]; [_library.window layoutIfNeeded];
                NSView *cell = [v viewAtColumn:0 row:[c[@"args"][0] integerValue] makeIfNecessary:YES], *line = nil; [cell layoutSubtreeIfNeeded];
                for (NSView *x in cell.subviews) if ([x isKindOfClass:NSClassFromString(@"LinkLine")]) line = x;
                NSRect f = [(id)line rectOf:[[line valueForKey:@"_links"] objectAtIndex:[c[@"args"][1] unsignedIntegerValue]]];
                NSPoint at = [line convertPoint:NSMakePoint(NSMidX(f), NSMidY(f)) toView:nil];
                const BOOL off = [c[@"args"][3] boolValue];
                NSEvent *(^mouse)(BOOL) = ^(BOOL up) { return [NSEvent mouseEventWithType:up ? NSEventTypeLeftMouseUp : NSEventTypeLeftMouseDown location:up && off ? NSMakePoint(at.x, at.y - 60) : at modifierFlags:0
                    timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:_library.window.windowNumber context:nil eventNumber:0 clickCount:1 pressure:up ? 0 : 1]; };
                void (^later)(double, void (^)(void)) = ^(double s, void (^f)(void)) { [NSRunLoop.mainRunLoop addTimer:[NSTimer timerWithTimeInterval:s repeats:NO block:^(NSTimer *t) { f(); }] forMode:NSRunLoopCommonModes]; };
                later(.01, ^{ [NSApp sendEvent:mouse(NO)]; });
                if ([c[@"args"][2] boolValue]) later(.1, ^{ [_library performSelector:@selector(refresh)]; [_library.window layoutIfNeeded]; });
                later(.3, ^{ [NSApp postEvent:mouse(YES) atStart:YES]; }); }
            if ([k isEqual:@"back"]) {   // a double click on the button in the toolbar
                NSView *v = [_library valueForKey:@"_back"]; [_library.window makeKeyAndOrderFront:nil]; [_library.window layoutIfNeeded];
                NSPoint at = [v convertPoint:NSMakePoint(NSMidX(v.bounds), NSMidY(v.bounds)) toView:nil];
                [(NSButton *)v performClick:nil];   // made-up mouse events don't press a button; the second click is one
                for (int up = 1; up >= 0; up--) {
                    NSEvent *ev = [NSEvent mouseEventWithType:up ? NSEventTypeLeftMouseUp : NSEventTypeLeftMouseDown location:at modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime
                        windowNumber:_library.window.windowNumber context:nil eventNumber:0 clickCount:2 pressure:up ? 0 : 1];
                    if (up) [NSApp postEvent:ev atStart:YES]; else [NSApp sendEvent:ev];
                } }
            if ([k isEqual:@"all"]) [(NSButton *)[_library valueForKey:@"_filterButton"] performClick:nil];
            if ([k isEqual:@"order"]) { NSPopUpButton *o = [_library valueForKey:@"_order"]; [o.menu performActionForItemAtIndex:[o indexOfItemWithTitle:c[@"args"][0]]]; }
            if ([k isEqual:@"seek"]) _library.bar.onSeek([c[@"args"][0] doubleValue]);
            if ([k isEqual:@"volume"]) _library.bar.onVolume([c[@"args"][0] floatValue]);
            if ([k isEqual:@"closelibrary"]) [_library.window performClose:nil];
            if ([k isEqual:@"closeplayer"]) [_win performClose:nil];
            if ([k isEqual:@"select"]) { NSCollectionView *g = [_library valueForKey:@"_grid"]; [_library.window makeKeyAndOrderFront:nil]; [_library.window makeFirstResponder:g];
                g.selectionIndexPaths = [NSSet setWithObject:[NSIndexPath indexPathForItem:[c[@"args"][0] integerValue] inSection:0]]; }
            if ([k isEqual:@"focus"]) { [_library.window makeKeyAndOrderFront:nil]; [_library.window makeFirstResponder:[_library valueForKey:@"_search"]]; }
            if ([k isEqual:@"goback"])   // ⌘[, given to the window itself: another launch may be in front
                [_library.window performKeyEquivalent:[NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:NSEventModifierFlagCommand timestamp:0
                    windowNumber:_library.window.windowNumber context:nil characters:@"[" charactersIgnoringModifiers:@"[" isARepeat:NO keyCode:33]];
            if ([k isEqual:@"key"]) {   // through the app, as a real key press: menu shortcuts get their chance
                NSString *ch = c[@"args"][0];
                BOOL arrow = [ch characterAtIndex:0] >= 0xF700;
                [NSApp sendEvent:[NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:(arrow ? NSEventModifierFlagFunction | NSEventModifierFlagNumericPad : 0) | ([c[@"args"] count] > 1 ? NSEventModifierFlagCommand : 0) timestamp:0
                    windowNumber:_library.window.windowNumber context:nil characters:ch charactersIgnoringModifiers:ch isARepeat:NO
                    keyCode:[ch isEqual:@" "] ? 49 : [ch isEqual:@"\x1b"] ? 53 : [ch isEqual:@"\r"] ? 36 : [ch characterAtIndex:0] == NSRightArrowFunctionKey ? 124 : [ch characterAtIndex:0] == NSLeftArrowFunctionKey ? 123 : [ch characterAtIndex:0] == NSDownArrowFunctionKey ? 125 : [ch isEqual:@"f"] ? 3 : 0]];
            }
            if ([k isEqual:@"snap"]) { NSView *v = ([c[@"args"] count] > 1 ? _win : _library.window).contentView.superview; NSBitmapImageRep *r = [v bitmapImageRepForCachingDisplayInRect:v.bounds];
                [v cacheDisplayInRect:v.bounds toBitmapImageRep:r]; [[r representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:c[@"args"][0] atomically:YES]; }
            NSMutableString *rows = [NSMutableString string];
            for (ListRow *r in [self listRows]) [rows appendString:@[@"i", @"A", @"W", @"t", @"Q"][(NSUInteger)r.kind]];
            NSMutableArray *names = [NSMutableArray array], *bad = [NSMutableArray array];
            for (QueueItem *q in _items) { [names addObject:q.url.lastPathComponent]; if (q.problem) [bad addObject:q.url.lastPathComponent]; }
            NSMutableArray *hits = [NSMutableArray array];
            NSCollectionView *hg = _library ? [_library valueForKey:@"_grid"] : nil;
            [hg layoutSubtreeIfNeeded];
            for (NSUInteger i = 0; i < (NSUInteger)[hg numberOfItemsInSection:0]; i++) [hits addObject:[[hg itemAtIndex:i] valueForKey:@"match"] ?: @"-"];
            NSResponder *fr = _library.window.firstResponder;
            NSOpenPanel *asked = [NSApp.modalWindow isKindOfClass:NSOpenPanel.class] ? (NSOpenPanel *)NSApp.modalWindow : nil;
            NSButton *pb = [_library valueForKey:@"_problems"];
            NSPopover *pl = [_library valueForKey:@"_problemList"];
            NSPopover *vl = [_library valueForKey:@"_versionList"];
            NSButton *vb = _library ? [[_library valueForKey:@"_page"] valueForKey:@"_versionsButton"] : nil;
            NSButton *fb = [_library valueForKey:@"_filterButton"], *bb = [_library valueForKey:@"_back"];
            NSPopover *ql = [_library valueForKey:@"_queueList"];
            NSMutableArray *queued = [NSMutableArray array];
            NSMutableArray *lefts = [NSMutableArray array];   // where the queue's headings start
            if (ql.shown) { TrackListView *l = (TrackListView *)ql.contentViewController.view; [l layoutSubtreeIfNeeded];
                for (NSUInteger i = 0; i < l.rows.count; i++) if (l.rows[i].kind != ListRowItem) { NSView *x = [(NSTableView *)l.keyView viewAtColumn:0 row:(NSInteger)i makeIfNecessary:YES]; [x layoutSubtreeIfNeeded]; [lefts addObject:@(round(x.subviews[1].frame.origin.x))]; } }
            if (ql.shown) for (ListRow *r in ((TrackListView *)ql.contentViewController.view).rows) [queued addObject:[NSString stringWithFormat:@"%@%@", r.playing ? @">" : @"", r.title]];
            NSDictionary *s = @{ @"hasbooklet": @(_library && ((AlbumPage *)[_library valueForKey:@"_page"]).hasBooklet), @"booklet": [NSUserDefaults.standardUserDefaults volatileDomainForName:@"booklets"][@"booklet"] ?: @"", @"queued": queued, @"revealed": [NSUserDefaults.standardUserDefaults volatileDomainForName:@"revealed"][@"path"] ?: @"", @"lefts": lefts, @"backtitle": _library ? ((AlbumPage *)[_library valueForKey:@"_page"]).backTitle : @"", @"section": @([[_library valueForKey:@"_section"] selectedSegment]),
                @"vbutton": !vb || vb.hidden ? @"" : vb.title, @"vlist": vl.shown ? ((VersionList *)vl.contentViewController).summary : @"", @"filter": !fb || fb.hidden ? @"" : fb.title, @"back": @(bb && !bb.hidden), @"backs": @([[_library valueForKey:@"_backs"] count]), @"problems": !pb || pb.hidden ? @"" : pb.title, @"listed": pl.shown ? @([(NSTableView *)((NSScrollView *)pl.contentViewController.view).documentView numberOfRows]) : @0, @"panel": asked ? asked.directoryURL.lastPathComponent ?: @"?" : @"", @"asks": asked.message ?: @"", @"problem": [self openItem].problem ?: @"", @"hits": hits, @"focus": !_library ? @"" : fr == hg ? @"grid" : [fr isKindOfClass:NSText.class] ? @"search" : fr == ((AlbumPage *)[_library valueForKey:@"_page"]).keyView ? @"page" : @"?",
                @"caret": @([fr isKindOfClass:NSTextView.class] ? (NSInteger)((NSTextView *)fr).selectedRange.location : -1), @"n": c[@"n"], @"items": names, @"bad": bad, @"cur": @(_cur), @"track": _trackIndex == NSNotFound ? @(-1) : @(_trackIndex),
                @"pos": @([self position]), @"playing": @(_player.rate != 0), @"opening": @(_opening), @"restored": @(_restored), @"rows": rows,
                @"list": @(!_list.hidden), @"button": @(!_listButton.hidden), @"left": _listButton.title, @"height": @(_win.contentView.frame.size.height),
                @"hint": @(!_hint.hidden), @"alert": @(_alert != nil), @"awake": @(_activity != nil), @"sub": _win.subtitle, @"title": _win.title, @"cover": @(_cover != nil), @"subs": @(_subs.tracks.count), @"names": [_items valueForKey:@"name"], @"window": @(_win.visible), @"library": @(_library.window.visible), @"bar": _library.barShown ? _library.bar.summary : @"", @"page": _library && ![[_library valueForKey:@"_page"] isHidden] ? [[_library valueForKey:@"_page"] summary] : @"", @"picked": @(_library ? [(NSTableView *)((AlbumPage *)[_library valueForKey:@"_page"]).keyView selectedRow] : -1),
                @"scrolled": @(_library ? ((AlbumPage *)[_library valueForKey:@"_page"]).keyView.enclosingScrollView.contentView.bounds.origin.y > 0 : NO), @"order": _library ? [[[[[_library valueForKey:@"_order"] itemArray] filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"state == 1"]] valueForKey:@"title"] componentsJoinedByString:@", "] : @"", @"volume": @(round(_player.volume * 100)), @"libbutton": @(!_libraryButton.hidden),
                @"albums": _library ? [[_library valueForKey:@"_shown"] valueForKey:@"title"] : @[], @"marked": _library.playingPath.lastPathComponent ?: @"",
                @"query": _library ? [[_library valueForKey:@"_search"] stringValue] : @"", @"total": _library ? [[_library valueForKey:@"_total"] stringValue] : @"",
                @"selected": @(_library ? [[[_library valueForKey:@"_grid"] selectionIndexPaths].anyObject item] : -1),
                @"chosen": [fr isKindOfClass:NSTextView.class] ? [((NSTextView *)fr).string substringWithRange:((NSTextView *)fr).selectedRange] : @"", @"year": _cue.year ?: _seg.year ?: @"",
                @"notes": [[[self listRows] valueForKey:@"note"] componentsJoinedByString:@"|"], @"card": [[_card valueForKey:@"_work"] stringValue], @"composer": MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo[MPMediaItemPropertyComposer] ?: @"" };
            fprintf(stderr, "QT %s\n", [[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:s options:0 error:nil] encoding:NSUTF8StringEncoding].UTF8String);
            if ([k isEqual:@"quit"]) [NSApp terminate:nil];
        });
    }
'''


def sh(*cmd):
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode:
        sys.exit(f'{" ".join(cmd[:4])} … failed:\n{(r.stdout + r.stderr)[-2000:]}')
    return r.stdout.strip()


def build(tmp, main, tsan):
    src = open(main).read()
    if src.count(ANCHOR) != 1:
        sys.exit('main.m has changed: the place for the test hook was not found')
    patched = f'{tmp}/main_test.m'
    with open(patched, 'w') as f:
        f.write(HOOK_IMPORT + src.replace(ANCHOR, HOOK + ANCHOR))
    files = re.search(r'^SRC=\((.*)\)', open(f'{ROOT}/build.sh').read(), re.M)[1].split()
    files += ['src/LibraryWindow.m', 'src/PlayerBar.m', 'src/AlbumPage.m', 'src/ProblemList.m', 'src/VersionList.m']
    brew = sh('brew', '--prefix')
    cmd = ['clang', '-fobjc-arc', '-Wno-deprecated-declarations', '-Wno-four-char-constants', f'-I{ROOT}/src', f'-I{brew}/include', patched,
           *(f'{ROOT}/{f}' for f in files), f'-L{brew}/lib', '-lavformat', '-lavcodec', '-lavutil', '-lswresample', '-lswscale', f'-Wl,-rpath,{brew}/lib']
    for fw in ('Cocoa', 'AVKit', 'AVFoundation', 'CoreMedia', 'CoreAudio', 'MediaPlayer'):
        cmd += ['-framework', fw]
    jobs = [cmd + ['-O2', '-o', f'{tmp}/app']]
    if tsan:
        jobs.append(cmd + ['-g', '-O1', '-fsanitize=thread', '-o', f'{tmp}/app_tsan'])
    with ThreadPoolExecutor(2) as ex:
        list(ex.map(lambda j: sh(*j), jobs))


def media(tmp):
    def make(rel, secs, tags=(), video=False):
        p = f'{tmp}/{rel}'
        os.makedirs(os.path.dirname(p), exist_ok=True)
        v = ['-f', 'lavfi', '-i', f'testsrc=s=640x360:r=24:d={secs}'] if video else []
        sh('ffmpeg', '-v', 'error', '-y', *v, '-f', 'lavfi', '-i', f'sine=300:r=48000:d={secs}', *(x for t in tags for x in ('-metadata', t)),
           *(['-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-c:a', 'ac3'] if video else []), p)
    titles = ['Quartet No. 1: I. Allegro', 'Quartet No. 1: II. Andante', 'Quartet No. 2: I. Presto', 'Quartet No. 2: II. Finale', 'Fugue']
    for n, t in enumerate(titles, 1):
        make(f'Quartets (1974)/{n}.flac', 8, [f'title={t}', 'album=Quartets', f'track={n}'])
    for n in (1, 2):
        make(f'Songs (2024)/{n}.flac', 5, [f'title=Song {n}', 'album=Songs', f'track={n}', 'date=2024', 'originaldate=1985-06-03'])
    make714 = lambda rel, tags: sh('ffmpeg', '-v', 'error', '-y', '-f', 'lavfi', '-i', 'anoisesrc=r=48000:d=8:a=0.01,pan=7.1.4|' +
        '|'.join(f'c{i}=c0' for i in range(12)), *(x for t in tags for x in ('-metadata', t)), '-c:a', 'wavpack', f'{tmp}/{rel}')
    for d in ('Zoë - One (1990)', 'Abe - Two (1980)'):
        os.makedirs(f'{tmp}/lib/{d}')
    make714('lib/Zoë - One (1990)/One.wv', ['artist=Zoë', 'album=One'])
    with open(f'{tmp}/lib/Zoë - One (1990)/One.cue', 'w') as f:
        f.write('PERFORMER "Zoë"\nTITLE "One"\nFILE "One.wv" WAVE\n  TRACK 01 AUDIO\n    TITLE "Été"\n    INDEX 01 00:00:00\n'
                '  TRACK 02 AUDIO\n    TITLE "Hiver"\n    INDEX 01 00:04:00\n')
    for n in (1, 2):
        make714(f'lib/Abe - Two (1980)/{n}.wv', [f'title=Part {n}', 'album=Two', 'artist=Abe', f'track={n}'])
    for d in (1, 2):
        os.makedirs(f'{tmp}/set/Box/disc{d}')
        for n in (1, 2):
            make714(f'set/Box/disc{d}/{n}.wv', [f'title=D{d} T{n}', 'album=Box', 'artist=Cy', f'track={n}'])
    for d in (1, 2):
        os.makedirs(f'{tmp}/cueset/Disc {d}')
        make714(f'cueset/Disc {d}/a.wv', ['artist=Cy'])
        with open(f'{tmp}/cueset/Disc {d}/a.cue', 'w') as f:
            f.write('PERFORMER "Cy"\nTITLE "Late"\nFILE "a.wv" WAVE\n  TRACK 01 AUDIO\n    TITLE "A"\n    INDEX 01 00:00:00\n')
    for x in (1, 2):   # 40 tracks each
        make714(f'long{x}.wv', [])
        os.makedirs(f'{tmp}/long/{x}')
        os.rename(f'{tmp}/long{x}.wv', f'{tmp}/long/{x}/a.wv')
        with open(f'{tmp}/long/{x}/a.cue', 'w') as f:
            f.write(f'TITLE "Long {x}"\nFILE "a.wv" WAVE\n' + ''.join(f'  TRACK {i + 1:02} AUDIO\n    TITLE "T{i + 1}"\n    INDEX 01 00:00:{i:02}\n' for i in range(40)))
    os.makedirs(f'{tmp}/comp/Mixed')
    os.makedirs(f'{tmp}/comp/List')
    for n, (title, who, by) in enumerate((('Trio: I. Allegro', 'Ada Bell', 'P'), ('Trio: II. Largo', 'Ada Bell', 'P'), ('Song', 'Cy Fox', 'Q'), ('Air', 'Cy Fox', 'P')), 1):
        make714(f'comp/Mixed/{n}.wv', [f'title={title}', f'composer={who}', 'album=Mixed', 'album_artist=P', f'artist={by}', f'track={n}'])
    make714('comp/List/List.wv', ['composer=Ada Bell; Cy Fox', 'artist=P'])
    with open(f'{tmp}/comp/List/List.cue', 'w') as f:
        f.write('PERFORMER "P"\nTITLE "List"\nFILE "List.wv" WAVE\n  TRACK 01 AUDIO\n    TITLE "A"\n    INDEX 01 00:00:00\n'
                '  TRACK 02 AUDIO\n    TITLE "B"\n    INDEX 01 00:04:00\n')
    for title, artist in (('Duo', 'Ida Berg;Olaf Lind'), ('Solo', 'Berg, Ida'), ('Trio', 'Olaf Lind & Una Voss'), ('Mix', 'Various Artists')):
        make(f'names/{title}/1.flac', 5, [f'album={title}', f'artist={artist}', 'track=1'])
    for title, year, label in (('L1', 1984, 'Nordlys;Alto'), ('L2', 1984, 'Nordlys'), ('L3', 1985, 'Alto')):
        make(f'labels/{title}/1.flac', 5, [f'album={title}', f'artist={title}', f'date={year}', f'label={label}'])
    for n in range(3):   # an album with so many booklets
        make(f'books/B{n}/1.flac', 5, [f'album=B{n}', 'track=1'])
        for b in range(n):
            open(f'{tmp}/books/B{n}/booklet{f" {b + 1}" if n > 1 else ""}.pdf', 'w').close()
    for d, layout, artist in (('Same (stereo)', 'stereo', 'Ida Berg'), ('Same (5.1)', '5.1', 'Ida Berg;Olaf Lind')):
        os.makedirs(f'{tmp}/vers/{d}')
        for n in (1, 2):
            sh('ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', f'anoisesrc=r=48000:d=5:a=0.01,pan={layout}|' + '|'.join(f'c{i}=c0' for i in range({'stereo': 2, '5.1': 6}[layout])),
               '-metadata', 'album=Same', '-metadata', f'artist={artist}', '-metadata', f'title=S{n}', '-metadata', f'track={n}', f'{tmp}/vers/{d}/{n}.flac')
    os.makedirs(f'{tmp}/rates/Rates')
    for n, rate in enumerate((44100, 44100, 96000), 1):
        sh('ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', f'sine=300:r={rate}:d=5', '-metadata', 'album=Rates', '-metadata', f'title=R{n}', '-metadata', f'track={n}', '-sample_fmt', 's16', f'{tmp}/rates/Rates/{n}.flac')
    make('filt/a/Solo/1.flac', 5, ['album=Solo', 'artist=Moe, Kit', 'track=1'])
    make('filt/b/Kit/1.flac', 5, ['album=Kit', 'artist=Kit', 'track=1'])   # splits the other's name
    make('comp/One/1.flac', 5, ['title=X', 'composer=Ada Bell (1801-1870)', 'album=One', 'artist=P', 'track=1'])
    make('comp/One/2.flac', 5, ['title=Y', 'composer=Ada Bell (1801-1870)', 'album=One', 'artist=P', 'track=2'])
    make('probs/Fine/1.flac', 1, ['album=Fine'])
    make('probs/Odd (1999)/1.flac', 1)
    sh('ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', 'sine=300:r=96000:d=1', f'{tmp}/probs/Odd (1999)/2.flac')
    os.makedirs(f'{tmp}/probs/Broken')
    with open(f'{tmp}/probs/Broken/x.wv', 'w') as f:
        f.write('not music')
    for x in 'ABC':
        make(f'new/{x}/1.flac', 1, [f'album={x}'])
    make('when/A/1.flac', 1, ['album=A'])
    os.makedirs(f'{tmp}/whenfilms')
    make('a2.flac', 4)
    make('a10.flac', 4)
    make('gone.flac', 8)
    make('film.mkv', 6, video=True)
    make('films/Little.Film.2001.1080p.mkv', 6, video=True)
    # Composed accents, as on a share; the app gets them decomposed, from a URL.
    make('accents/Été.flac', 8)
    with open(f'{tmp}/accents/Été.cue', 'w') as f:
        f.write('TITLE "Saisons"\nFILE "Été.flac" WAVE\n  TRACK 01 AUDIO\n    TITLE "A"\n    INDEX 01 00:00:00\n  TRACK 02 AUDIO\n    TITLE "B"\n    INDEX 01 00:04:00\n')
    sh('ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', 'color=red:s=300x300', '-frames:v', '1', f'{tmp}/accents/Été.jpg')
    make('accents/films/Fête.mkv', 6, video=True)
    make('accents/films/Autre.mkv', 1, video=True)
    with open(f'{tmp}/accents/films/Fête.srt', 'w') as f:
        f.write('1\n00:00:01,000 --> 00:00:02,000\nBonjour\n')
    for name in ('bad.mkv', 'cover.jpg', 'a2.cue'):
        with open(f'{tmp}/{name}', 'w') as f:
            f.write('not media\n')


def cases(t):
    q, s, a2, a10, film, bad = (f'{t}/{x}' for x in ('Quartets (1974)', 'Songs (2024)', 'a2.flac', 'a10.flac', 'film.mkv', 'bad.mkv'))
    # Each launch: (seconds, action, arguments, {what: expected value or test}).
    return {
        'album, list, queue': [[
            (.5, 'play', [q], {'opening': True}),
            (4, 'state', [], {'track': 0, 'playing': True, 'rows': 'AWttWttt', 'list': True, 'button': True, 'left': '4', 'year': '1974', 'awake': False}),
            (4.2, 'add', [a10, film, a2, f'{t}/cover.jpg', f'{t}/a2.cue'],   # by name, only what plays
             {'items': ['Quartets (1974)', 'a2.flac', 'a10.flac', 'film.mkv'], 'cur': 0, 'rows': 'AWttWtttQiii', 'left': '7', 'height': lambda h: h > 560}),
            (5, 'next', [], {'track': 1}), (5.3, 'next', [], {'track': 2}),
            (6.5, 'prev', [], {'track': 1}),   # within its first 3 s
            (8, 'list', [], {'list': False, 'button': True, 'height': 260}), (9, 'list', [], {'list': True, 'height': lambda h: h > 560}),
            (10, 'row', [7], {'track': 4, 'playing': True}),
            (11, 'next', [], {'cur': 1, 'opening': True}),
            (13, 'state', [], {'cur': 1, 'playing': True, 'rows': 'iiQii'}),
            (13.2, 'clear', [], {'items': ['Quartets (1974)', 'a2.flac'], 'rows': 'ii'})]],
        'several sample rates': [[   # one item; the format shown is that of the track
            (.5, 'library', [f'{t}/rates'], {}), (3, 'page', [0], {'albums': ['Rates'], 'page': lambda p: 'Mono · 44.1 and 96 kHz' in p}), (3.2, 'page', [-1], {}),
            (3.4, 'open', [0, False], {'items': ['Rates']}),
            (5.5, 'state', [], {'track': 0, 'playing': True, 'sub': lambda x: x.startswith('Mono · FLAC · 44.1 kHz')}),
            (5.7, 'bar', ['next'], {'track': 1}), (9.7, 'state', [], {'track': 1, 'bar': lambda b: 'FLAC · 44.1 kHz' in b}),
            (12.5, 'state', [], {'items': ['Rates'], 'track': 2, 'playing': True, 'bar': lambda b: 'FLAC · 96 kHz' in b, 'sub': lambda x: x.startswith('Mono · FLAC · 96 kHz')}),   # played into it
            (12.7, 'bar', ['prev'], {}), (13.7, 'state', [], {'playing': True, 'sub': lambda x: '96 kHz' in x or '44.1 kHz' in x})]],
        'folder of folders': [[
            (.5, 'ask', ['open'], {}), (2, 'choose', [f'{t}/set/Box'], {}),
            (3.5, 'state', [], {'panel': 'Box', 'asks': lambda m: '“Box” has no tracks' in m, 'items': []}),   # goes on in there
            (3.7, 'choose', [f'{t}/set/Box/disc2'], {}), (6, 'state', [], {'panel': '', 'items': ['disc2'], 'playing': True}),
            (6.2, 'ask', ['add'], {}), (7.5, 'choose', [f'{t}/set'], {}), (9, 'state', [], {'panel': 'set', 'items': ['disc2']}),
            (9.2, 'choose', [], {}), (10, 'state', [], {'panel': '', 'items': ['disc2']}),   # canceled
            (10.2, 'play', [f'{t}/set/Box'], {}), (11.5, 'state', [], {'bad': ['Box'], 'alert': True, 'problem': lambda m: 'Open one of the folders' in m})]],   # dropped
        'library problems': [[
            (.5, 'library', [f'{t}/probs'], {}), (3, 'state', [], {'albums': ['Fine'], 'problems': '2 problems', 'listed': 0}),
            (3.2, 'problems', [], {}), (4, 'state', [], {'listed': 2}), (4.2, 'problems', [], {}), (5.2, 'state', [], {'listed': 0}),
            (5.4, 'section', [1], {'problems': ''})]],
        'library': [[
            (.5, 'library', [f'{t}/lib'], {'library': True}),
            (4, 'state', [], {'albums': ['Two', 'One'], 'total': '2 albums · 4 tracks · 0 min', 'window': True, 'playing': False}),
            (4.2, 'search', ['ete ZOE'], {'albums': ['One']}), (4.4, 'search', [''], {'albums': ['Two', 'One']}),
            (4.6, 'open', [1, False], {'items': ['One.wv'], 'opening': True, 'marked': 'One.wv'}),
            (5, 'open', [0, True], {'items': ['One.wv', 'Abe - Two (1980)'], 'cur': 0}),
            (7, 'state', [], {'playing': True, 'rows': 'AttQi'}),
            (7.2, 'focus', [], {}), (7.4, 'key', [' '], {'playing': True, 'query': ' '}),   # typed, not Play/Pause
            (7.6, 'search', [''], {}), (7.8, 'select', [0], {'selected': 0}),
            (8, 'key', ['\uf703'], {'selected': 1, 'pos': lambda p: p < 7}),   # → moves in the grid, no skip
            (8.2, 'key', [' '], {'playing': False}), (8.4, 'key', [' '], {'playing': True}),
            (8.6, 'closeplayer', [], {'library': True, 'playing': True}),   # music goes on
            (9.2, 'select', [0], {}), (9.4, 'key', ['\r'], {'window': False, 'cur': 1, 'marked': 'Abe - Two (1980)'}),
            (12, 'state', [], {'playing': True, 'window': False, 'rows': 'iAttQi'})], [
            (2.8, 'section', [1], {'albums': []}), (2.9, 'library', [f'{t}/films'], {}), (5, 'state', [], {'albums': ['Little Film'], 'total': '1 film · 0 min'}),
            (5.2, 'open', [0, False], {'items': ['Little.Film.2001.1080p.mkv']}), (8, 'state', [], {'playing': True, 'window': True, 'libbutton': False, 'marked': 'Little.Film.2001.1080p.mkv'}),
            (8.2, 'section', [0], {'albums': ['Two', 'One']}), (8.4, 'section', [1], {'albums': ['Little Film']})], [
            (3, 'state', [], {'albums': ['Little Film'], 'library': True})]],
        'library bar': [[
            (.5, 'library', [f'{t}/lib'], {'bar': ''}), (1, 'closeplayer', [], {'window': False, 'library': True}),
            (3, 'open', [1, False], {'window': False, 'bar': lambda b: 'Opening' in b}),
            (6, 'state', [], {'window': False, 'playing': True, 'bar': 'Été | Zoë · One | 7.1.4 · WavPack · 48 kHz · 32-bit | 0:04 | playing'}),
            (6.2, 'bar', ['play'], {'playing': False}), (6.4, 'bar', ['next'], {'track': 1, 'bar': 'Hiver | Zoë · One | 7.1.4 · WavPack · 48 kHz · 32-bit | 0:04 | paused'}),
            (6.8, 'seek', [1], {'pos': lambda p: 4.9 < p < 5.1}),   # in the track
            (7, 'volume', [.01], {'volume': 1}), (7.2, 'bar', ['open'], {'window': False, 'page': lambda p: p.startswith('One') and '>Hiver' in p}), (7.6, 'bar', ['open'], {'window': False, 'library': True, 'page': ''}),
            (7.8, 'add', [film], {}), (8, 'bar', ['next'], {'cur': 1, 'opening': True}),
            (11, 'state', [], {'window': True, 'playing': True}),   # a film needs the player
            (11.2, 'closeplayer', [], {'window': False, 'playing': False}),
            (11.4, 'bar', ['play'], {'window': True, 'playing': True}),
            (11.6, 'bar', ['prev'], {}), (14, 'state', [], {'window': True, 'libbutton': True}), (14.2, 'closeplayer', [], {'window': False}),
            (14.4, 'open', [0, False], {}), (16.5, 'state', [], {'playing': True, 'window': False}),
            (16.7, 'closelibrary', [], {'library': False, 'window': True, 'playing': True})], [   # else the music would stop
            (3, 'state', [], {'library': False, 'window': True, 'restored': True})]],
        'bar: page and queue': [[
            (.5, 'library', [f'{t}/lib'], {}), (.6, 'closeplayer', [], {}), (.7, 'section', [1], {}), (.8, 'library', [f'{t}/films'], {}), (1, 'section', [0], {}),
            (3, 'open', [1, False], {}), (5, 'bar', ['play'], {'playing': False}),
            (5.2, 'search', ['two'], {'albums': ['Two']}), (5.4, 'bar', ['open'], {'page': lambda p: p.startswith('One'), 'backtitle': 'Albums', 'window': False}),   # not among what the search found
            (5.6, 'key', ['\x1b'], {'page': '', 'query': 'two', 'albums': ['Two']}),
            (5.8, 'page', [0], {'page': lambda p: p.startswith('Two')}), (6, 'bar', ['open'], {'page': lambda p: p.startswith('One'), 'backtitle': 'Back'}),
            (6.2, 'bar', ['open'], {'page': lambda p: p.startswith('Two'), 'backtitle': 'Albums', 'query': 'two'}), (6.4, 'page', [-1], {}), (6.5, 'search', [''], {}),
            (6.6, 'page', [1], {'page': lambda p: p.startswith('One')}), (6.8, 'bar', ['open'], {'page': '', 'section': 0}),   # opened by hand: back to the albums
            (7.2, 'section', [1], {}), (7.3, 'search', ['film'], {'albums': ['Little Film']}), (7.5, 'bar', ['open'], {'section': 0, 'page': lambda p: p.startswith('One'), 'backtitle': 'Movies'}),
            (7.7, 'name', [0, 1], {'filter': 'Zoë', 'page': ''}), (8, 'goback', [], {'page': lambda p: p.startswith('One'), 'backtitle': 'Movies'}),   # over the artist and back
            (8.2, 'bar', ['open'], {'section': 1, 'page': '', 'query': 'film', 'albums': ['Little Film']}), (8.4, 'section', [0], {}),
            (8.6, 'queue', [], {}), (9.4, 'state', [], {'queued': ['Now Playing', '>One', 'Nothing queued']}),
            (9.5, 'add', [a2, a10], {'queued': ['Now Playing', '>One', 'Queue', 'a2.flac', 'a10.flac'], 'lefts': lambda x: len(x) == 2 and x[0] == x[1]}),
            (9.7, 'qrow', [1], {'cur': 0, 'playing': True, 'opening': False}),   # paused: goes on
            (9.9, 'qrow', [4], {'cur': 2, 'opening': True}), (12, 'state', [], {'playing': True, 'window': False, 'queued': lambda r: r[0] == 'Now Playing' and r[2] == 'Nothing queued'}),
            (12.2, 'add', [a2], {}), (12.4, 'qclear', [], {'items': ['One.wv', 'a2.flac', 'a10.flac']}), (12.6, 'queue', [], {}), (13.4, 'state', [], {'queued': []}),
            (13.6, 'bar', ['open'], {'window': True, 'page': ''})]],   # not in the library: the player
        'bar: opened by folder or cue sheet': [[
            (.5, 'library', [f'{t}/lib'], {}), (3, 'play', [f'{t}/lib/Zoë - One (1990)'], {}), (5.5, 'closeplayer', [], {'playing': True, 'marked': 'One.wv'}),
            (5.7, 'bar', ['open'], {'window': False, 'page': lambda p: p.startswith('One') and '>' in p}),
            (5.9, 'track', [0, 1], {'items': lambda i: len(i) == 1, 'opening': False}), (6.4, 'state', [], {'track': 1, 'playing': True}),   # a jump, not opened again
            (6.5, 'queue', [], {}), (7, 'state', [], {'lefts': lambda x: len(x) > 1 and set(x) == {x[0]} and x[0] < 30}), (7.1, 'qrow', [1], {'pos': lambda p: p > 4, 'playing': True}),   # playing: left alone
            (7.3, 'seek', [3.5], {}), (9.5, 'state', [], {'playing': False, 'pos': lambda p: p > 7}),
            (9.7, 'qrow', [1], {'opening': False}), (10.5, 'state', [], {'playing': True, 'pos': lambda p: p < 3, 'cur': 0}),   # at its end: again
            (10.7, 'play', [f'{t}/lib/Zoë - One (1990)/One.cue'], {}), (13, 'closeplayer', [], {'marked': 'One.wv'}),
            (13.2, 'bar', ['open'], {'window': False, 'page': ''}), (13.4, 'bar', ['open'], {'window': False, 'page': lambda p: p.startswith('One')})]],
        'search': [[
            (.5, 'library', [f'{t}/lib'], {}), (3, 'key', ['f', 'cmd'], {'focus': 'search', 'hits': ['', '']}),
            (3.2, 'type', ['hiv'], {'albums': ['One'], 'hits': ['♪ Hiver'], 'focus': 'search', 'caret': 3}),
            (3.3, 'key', ['\uf702'], {'caret': 2}),   # ← moves in the text, no skip
            (3.35, 'edit', ['a'], {'chosen': 'hiv'}),
            (3.4, 'key', ['\r'], {'focus': 'grid', 'selected': 0, 'items': []}),
            (3.6, 'click', [0, 1], {}), (4.2, 'state', [], {'focus': 'page', 'picked': 1, 'page': lambda p: '*Hiver' in p and '*Été' not in p, 'items': []}),
            (4.4, 'key', ['\r'], {'opening': True}), (7, 'state', [], {'playing': True, 'track': 1}),
            (7.2, 'key', ['\x1b'], {'page': '', 'query': 'hiv', 'focus': 'grid'}), (7.4, 'key', ['\x1b'], {'query': '', 'albums': ['Two', 'One'], 'hits': ['', '']}),
            (7.6, 'key', ['f', 'cmd'], {'focus': 'search'}), (7.7, 'type', ['part'], {'albums': ['Two'], 'hits': ['♪ Part 1  +1']}),
            (7.8, 'key', ['\x1b'], {'query': '', 'focus': 'search'}), (7.9, 'key', ['\uf701'], {'focus': 'grid', 'selected': 0})]],
        'sorting': [[
            (.5, 'library', [f'{t}/lib'], {}), (3, 'state', [], {'albums': ['Two', 'One'], 'order': 'By Artist, Ascending'}),
            (3.2, 'order', ['Descending'], {'albums': ['One', 'Two'], 'order': 'By Artist, Descending'}),
            (3.4, 'order', ['By Year'], {'albums': ['Two', 'One'], 'order': 'By Year, Ascending'}),   # each has its own direction
            (3.6, 'order', ['By Date'], {'order': 'By Date, Descending'}), (3.8, 'section', [1], {'order': 'By Title, Ascending'}),
            (4, 'section', [0], {'order': 'By Date, Descending'}), (4.2, 'order', ['By Artist'], {'albums': ['One', 'Two'], 'order': 'By Artist, Descending'})], [
            (3, 'state', [], {'albums': ['One', 'Two'], 'order': 'By Artist, Descending'})]],
        'album page': [[
            (.5, 'library', [f'{t}/lib'], {}), (1, 'closeplayer', [], {}), (3, 'click', [1, 1], {}),
            (3.3, 'state', [], {'page': 'One | 1990 · 2 tracks · 0:08 · 7.1.4 · 48 kHz | Été 0:04, Hiver 0:04', 'items': []}),
            (3.5, 'track', [0, 1], {'window': False, 'opening': True}),
            (6, 'state', [], {'playing': True, 'track': 1, 'pos': lambda p: 4 <= p < 7.5, 'page': lambda p: '>Hiver' in p}),
            (6.1, 'track', [0, 0], {'cur': 0, 'opening': False}), (6.6, 'state', [], {'track': 0, 'items': ['One.wv'], 'page': lambda p: '>Été' in p}),
            (6.8, 'key', ['\x1b'], {'page': ''}),   # Esc
            (7.6, 'click', [0, 2], {}),   # a double click plays the album
            (10, 'state', [], {'items': ['One.wv', 'Abe - Two (1980)'], 'cur': 1, 'playing': True, 'track': 0, 'page': lambda p: p.startswith('Two') and '>Part 1' in p}),
            (10.2, 'section', [1], {'page': ''}), (10.4, 'section', [0], {'page': ''}), (10.6, 'page', [0], {}), (10.8, 'search', ['zoe'], {'albums': ['One']})]],
        'artist filter': [[
            (.5, 'library', [f'{t}/names'], {}), (3, 'state', [], {'albums': ['Solo', 'Duo', 'Trio', 'Mix'], 'filter': '', 'back': False}),
            (3.2, 'search', ['mono'], {}), (3.3, 'page', [1], {'page': lambda p: p.startswith('Duo')}),
            (3.5, 'name', [0, 2], {}),   # a double click counts once
            (4.4, 'state', [], {'albums': ['Solo', 'Duo'], 'filter': 'Ida Berg', 'back': True, 'backs': 1, 'page': '', 'query': '', 'focus': 'grid', 'items': [], 'total': '2 albums · 2 tracks · 0 min'}),
            (4.6, 'key', ['f', 'cmd'], {'focus': 'search'}), (4.7, 'type', ['duo'], {'albums': ['Duo'], 'filter': 'Ida Berg'}),   # within the artist
            (4.8, 'key', ['\x1b'], {'query': '', 'albums': ['Solo', 'Duo'], 'filter': 'Ida Berg'}),
            (4.9, 'key', ['\x1b'], {'filter': '', 'albums': ['Solo', 'Duo', 'Trio', 'Mix'], 'back': False, 'focus': 'search'}),
            (5, 'search', ['mono'], {}), (5.1, 'page', [1], {}), (5.3, 'name', [1, 1], {'albums': ['Duo', 'Trio'], 'filter': 'Olaf Lind'}),
            (5.9, 'page', [1], {'back': False, 'page': lambda p: p.startswith('Trio')}), (6.1, 'name', [1, 1], {'albums': ['Trio'], 'filter': 'Una Voss'}),
            (6.7, 'goback', [], {'page': lambda p: p.startswith('Trio'), 'filter': 'Olaf Lind', 'focus': 'page'}),   # back, a step at a time
            (6.9, 'goback', [], {'page': '', 'filter': 'Olaf Lind', 'back': True}),
            (7.1, 'goback', [], {'page': lambda p: p.startswith('Duo'), 'filter': '', 'back': False, 'query': 'mono'}),   # the search, too
            (7.3, 'goback', [], {'page': '', 'albums': ['Solo', 'Duo', 'Trio', 'Mix']}),
            (7.4, 'search', [''], {}), (7.5, 'page', [0], {}), (7.7, 'name', [0, 1], {'albums': ['Solo', 'Duo'], 'filter': 'Berg, Ida'}), (8.3, 'select', [0], {}),
            (8.4, 'key', ['\x1b'], {'filter': '', 'focus': 'grid'}),
            (8.6, 'page', [0], {}), (8.8, 'name', [0, 1], {'filter': 'Berg, Ida'}), (9.4, 'all', [], {'filter': '', 'back': False}),
            (9.6, 'page', [0], {}), (9.8, 'name', [0, 1], {'filter': 'Berg, Ida'}), (10.4, 'section', [1], {'filter': '', 'back': False}), (10.6, 'section', [0], {'filter': '', 'items': [], 'albums': ['Solo', 'Duo', 'Trio', 'Mix']}),
            (10.8, 'page', [0], {}), (11, 'name', [0, 1], {'filter': 'Berg, Ida'}), (11.8, 'back', [], {}), (12.2, 'state', [], {'filter': '', 'page': lambda p: p.startswith('Solo'), 'items': []})]],
        'year and label': [[
            (.5, 'library', [f'{t}/labels'], {}), (3, 'page', [0], {'albums': ['L1', 'L2', 'L3'], 'page': lambda p: p.startswith('L1 | 1984 · 0:05 · ') and ' kHz · Nordlys; Alto | ' in p}),
            (3.2, 'name', [2, 1, 1], {'albums': ['L1', 'L3'], 'filter': 'Alto', 'page': ''}), (3.8, 'goback', [], {'filter': '', 'page': lambda p: p.startswith('L1')}),
            (4.2, 'name', [0, 2, 1], {}), (5, 'state', [], {'albums': ['L1', 'L2'], 'filter': '1984', 'items': []}),
            (5.2, 'key', ['\x1b'], {'filter': '', 'albums': ['L1', 'L2', 'L3']}), (5.4, 'search', ['nordl'], {'albums': ['L1', 'L2']})]],
        'booklet': [[
            (.5, 'library', [f'{t}/books'], {}), (3, 'page', [1], {'albums': ['B0', 'B1', 'B2']}), (3.6, 'state', [], {'hasbooklet': True}), (3.8, 'booklet', ['press'], {'booklet': 'booklet.pdf'}),
            (4, 'page', [0], {'hasbooklet': False}), (4.6, 'state', [], {'hasbooklet': False}), (4.8, 'booklet', ['menu', 0], {}), (5.6, 'state', [], {'booklet': 'Show in Finder'}),
            (5.8, 'booklet', ['menu', 1], {}), (6.6, 'state', [], {'booklet': 'Open Booklet'}), (6.8, 'booklet', ['menu', 2], {}), (7.6, 'state', [], {'booklet': 'Open Booklet|booklet 1|booklet 2'})]],
        'show in finder': [[
            (.5, 'library', [f'{t}/books', f'{t}/films'], {}), (3, 'reveal', [], {'revealed': 'none'}), (3.2, 'select', [2], {}), (3.4, 'reveal', [], {'revealed': 'B2'}),
            (3.6, 'page', [1], {}), (3.8, 'reveal', [], {'revealed': 'B1'}), (4, 'reveal', ['cover'], {'revealed': 'B1'}), (4.2, 'page', [-1], {}), (4.4, 'reveal', [], {'revealed': 'B2'})]],
        'composer link': [[   # opening an album from the list marks the composer's tracks, unless all are theirs
            (.5, 'library', [f'{t}/comp'], {}), (3, 'page', [2], {'albums': ['List', 'Mixed', 'One'], 'page': lambda p: p.startswith('One') and '| Composed by Ada Bell |' in p}),
            (3.2, 'name', [0, 2, 2], {}), (4, 'state', [], {'albums': ['List', 'Mixed', 'One'], 'filter': 'Ada Bell', 'page': '', 'items': []}),
            (4.2, 'page', [1], {'picked': 1, 'page': lambda p: '*I. Allegro' in p and '*II. Largo' in p and p.count('*') == 2}),
            (4.4, 'goback', [], {'page': ''}), (4.6, 'page', [2], {'page': lambda p: p.startswith('One') and '*' not in p}), (4.8, 'goback', [], {}),
            (5, 'search', ['song'], {'albums': ['Mixed']}), (5.2, 'page', [0], {'page': lambda p: '*Song' in p and p.count('*') == 1}),   # the search counts
            (5.4, 'key', ['\x1b'], {'page': ''}), (5.6, 'all', [], {'filter': ''})]],
        'composer clicked during a refresh': [[
            (.5, 'library', [f'{t}/comp'], {}), (3, 'page', [1], {'page': lambda p: p.startswith('Mixed')}),
            (4, 'rownamehold', [4, 0, 0, 1], {}), (5, 'state', [], {'filter': '', 'page': lambda p: p.startswith('Mixed')}),   # let go beside it: no click
            (5.2, 'rownamehold', [4, 0, 1, 1], {}), (6.2, 'state', [], {'filter': '', 'page': lambda p: p.startswith('Mixed')}),
            (6.4, 'rownamehold', [4, 0, 1, 0], {}), (7.4, 'state', [], {'filter': 'Cy Fox', 'page': '', 'items': []})]],
        'composers in the track list': [[   # a click beside a name or on a title is not one on the link (that it selects or plays needs the real mouse: the table ignores made-up clicks)
            (.5, 'library', [f'{t}/comp'], {}), (3, 'page', [1], {'page': lambda p: p.startswith('Mixed') and 'Trio (Ada Bell)' in p}),
            (4, 'rowname', [3, -1, 1], {}), (4.6, 'state', [], {'filter': '', 'items': [], 'page': lambda p: p.startswith('Mixed')}),
            (4.8, 'rowname', [4, 0, 1], {}), (5.6, 'state', [], {'albums': ['List', 'Mixed'], 'filter': 'Cy Fox', 'page': '', 'items': []}),
            (5.8, 'page', [1], {'page': lambda p: '*Song' in p and '*Air' in p and p.count('*') == 2}), (6, 'goback', [], {'page': ''}),
            (6.2, 'goback', [], {'filter': '', 'page': lambda p: p.startswith('Mixed')}),
            (7, 'rowname', [0, 0, 1], {}), (7.8, 'state', [], {'albums': ['List', 'Mixed', 'One'], 'filter': 'Ada Bell', 'page': '', 'items': []}),   # on the heading of a work
            (8, 'goback', [], {'filter': '', 'page': lambda p: p.startswith('Mixed')}),
            (9, 'rowname', [3, -2, 1], {}), (9.6, 'state', [], {'filter': '', 'page': lambda p: p.startswith('Mixed')})]],
        'search: every track fits': [[   # none is tinted, the first is still selected, and Return plays it
            (.5, 'library', [f'{t}/lib'], {}), (3, 'search', ['part'], {'albums': ['Two']}), (3.2, 'page', [0], {'picked': 0, 'page': lambda p: '*' not in p}),
            (3.6, 'key', ['\r'], {'opening': True}), (6, 'state', [], {'playing': True, 'track': 0})]],
        'discs of one file each': [[
            (.5, 'library', [f'{t}/cueset'], {}), (3, 'open', [0, False], {'albums': ['Late'], 'names': lambda n: n[1] == 'a.wv · Disc 2'}), (6, 'state', [], {'names': lambda n: n[0] == 'Late · Disc 1'}),
            (6.2, 'next', [], {}), (9, 'state', [], {'names': ['Late · Disc 1', 'Late · Disc 2'], 'playing': True}), (9.2, 'play', [f'{t}/cueset/Disc 1/a.cue'], {'title': 'cueset · Disc 1'})]],
        'filter while scanning': [[
            (.5, 'library', [f'{t}/filt/a'], {}), (3, 'page', [0], {}), (3.3, 'namehold', [], {'albums': ['Solo'], 'filter': 'Moe, Kit', 'page': ''}),
            (3.6, 'library', [f'{t}/filt/b'], {}), (6, 'state', [], {'albums': ['Solo'], 'filter': 'Moe, Kit'}), (6.2, 'all', [], {'albums': ['Kit', 'Solo']})]],
        'looks for changes': [[   # at launch and when asked, not when shown again or at a change of section
            (.5, 'library', [f'{t}/when'], {}), (2.5, 'section', [1], {}), (2.6, 'library', [f'{t}/whenfilms'], {}), (3.5, 'section', [0], {'albums': ['A']}),
            (3.6, 'bring', [f'{t}/new/B', f'{t}/when/B'], {}), (3.8, 'closelibrary', [], {'library': False}), (4.2, 'library', [], {'library': True}),
            (4.4, 'section', [1], {}), (4.6, 'section', [0], {}), (6.5, 'state', [], {'albums': ['A']}),
            (6.6, 'look', [], {}), (8.5, 'state', [], {'albums': ['A', 'B']}),
            (8.6, 'bring', [f'{t}/new/C', f'{t}/when/C'], {}), (8.7, 'bring', [f'{t}/films/Little.Film.2001.1080p.mkv', f'{t}/whenfilms/Little.Film.2001.1080p.mkv'], {})], [
            (3.5, 'state', [], {'albums': ['A', 'B', 'C']}), (3.6, 'section', [1], {'albums': ['Little Film']})]],
        'versions': [[
            (.5, 'library', [f'{t}/vers'], {}), (3, 'page', [0], {'albums': ['Same'], 'total': '1 album · 2 tracks · 0 min', 'vbutton': '2 Versions', 'page': lambda p: '5.1 · 48 kHz' in p}),
            (3.2, 'versions', [], {}), (4, 'state', [], {'vlist': lambda v: re.sub(r' · \d\d-bit', '', v) == 'Same (5.1) | 5.1 · FLAC · 48 kHz · 2 tracks · 0:10 | Viewing · ✓ Primary\nSame (stereo) | Stereo · FLAC · 48 kHz · 2 tracks · 0:10 | '}),
            (4.1, 'version', [1], {}), (5, 'state', [], {'vlist': '', 'page': lambda p: 'Stereo · 48 kHz' in p}),   # its page
            (5.1, 'track', [0, 1], {'items': ['Same (stereo)']}), (7.5, 'state', [], {'playing': True, 'track': 1, 'page': lambda p: '>S2' in p}),
            (7.6, 'versions', [], {}), (8.2, 'vpress', [1, 'Make Primary'], {}),
            (8.4, 'state', [], {'albums': ['Same'], 'vlist': lambda v: v.startswith('Same (stereo)') and 'Viewing · ✓ Primary' in v.split('\n')[0]}),   # the list stays, in its new order
            (8.5, 'version', [1, 'Remove from Group'], {'albums': ['Same', 'Same'], 'vbutton': 'Versions', 'vlist': lambda v: v.endswith('Not in the group') and '✓' not in v}),
            (8.7, 'vpress', [1, 'Return to Group'], {'albums': ['Same'], 'vbutton': '2 Versions'}), (8.8, 'key', ['\x1b'], {}),
            (9.4, 'page', [-1], {'page': '', 'vlist': ''}), (9.5, 'search', ['5.1'], {'albums': ['Same']}), (9.6, 'page', [0], {'page': lambda p: '5.1 · 48 kHz' in p}),   # what the search fits
            (9.8, 'name', [1, 1], {'albums': ['Same'], 'filter': 'Olaf Lind', 'query': ''}), (10.6, 'page', [0], {'page': lambda p: '5.1 · 48 kHz' in p}),
            (10.8, 'page', [-1], {}), (10.9, 'all', [], {}), (11, 'page', [0], {'page': lambda p: 'Stereo · 48 kHz' in p})], [   # chosen above
            (3, 'page', [0], {'vbutton': '2 Versions', 'page': lambda p: 'Stereo · 48 kHz' in p})]],
        'album page: a set of discs': [[
            (.5, 'library', [f'{t}/set'], {}), (3, 'page', [0], {'albums': ['Box'], 'page': lambda p: p.startswith('Box') and '2 discs' in p}),
            (3.2, 'track', [0, 1], {'items': ['disc1', 'disc2'], 'cur': 0}), (6, 'state', [], {'playing': True, 'track': 1}),
            (6.2, 'track', [1, 1], {'items': ['disc1', 'disc2'], 'cur': 1}),   # disc 2 was waiting: not twice
            (9, 'state', [], {'playing': True, 'track': 1}),
            (9.1, 'pick', [4], {'picked': 4}), (9.15, 'refresh', [], {'picked': 4}),   # kept when the list is filled again
            (9.2, 'open', [0, False], {'items': ['disc1', 'disc2', 'disc1', 'disc2'], 'cur': 2}),
            (12, 'open', [0, False], {'items': ['disc1', 'disc2', 'disc1', 'disc1', 'disc2'], 'cur': 3}),
            (15, 'state', [], {'playing': True})], [
            (3, 'state', [], {'items': ['disc1'], 'restored': True}), (3.2, 'page', [0], {}),
            (3.4, 'track', [0, 1], {'items': ['disc1', 'disc2'], 'cur': 0, 'playing': True, 'opening': False}),   # disc 2 follows
            (4.4, 'state', [], {'track': 1})]],
        'album page: another album': [[
            (.5, 'library', [f'{t}/long'], {}), (4, 'page', [0], {'page': lambda p: p.startswith('Long 1'), 'scrolled': False}),
            (4.3, 'pick', [39], {'picked': 39, 'scrolled': True}), (4.6, 'page', [-1], {'page': ''}),
            (4.9, 'page', [1], {'page': lambda p: p.startswith('Long 2'), 'picked': -1, 'scrolled': False})]],
        'library again': [[
            (.5, 'library', [f'{t}/lib'], {}), (3, 'open', [0, False], {})], [
            (3, 'state', [], {'library': True, 'window': False, 'albums': ['Two', 'One'], 'restored': True, 'playing': False, 'bar': lambda b: b.endswith('paused')}),
            (3.2, 'bar', ['play'], {'playing': True, 'window': False})]],
        'files that fail, going back': [[
            (.5, 'play', [a2], {}), (2, 'add', [bad, s], {'items': ['a2.flac', 'bad.mkv', 'Songs (2024)']}),
            (8, 'state', [], {'cur': 2, 'bad': ['bad.mkv'], 'alert': False, 'playing': True, 'sub': lambda x: x.startswith('Skipped bad.mkv'), 'year': '1985'}),
            (8.2, 'row', [1], {'cur': 1}),   # by hand: fails again, on to the next
            (10.5, 'prev', [], {'cur': 0}),   # over the one that fails
            (12.5, 'state', [], {'cur': 0, 'playing': True}),
            (12.7, 'clear', [], {}), (12.9, 'add', [bad], {}),
            (18, 'state', [], {'cur': 1, 'alert': True, 'awake': False}),
            (18.2, 'add', [a10], {'cur': 2}), (20, 'state', [], {'playing': True, 'alert': False})]],
        'film and music': [[
            (.5, 'play', [film], {}), (1, 'add', [s], {}),
            (4, 'state', [], {'cur': 0, 'playing': True, 'list': False, 'button': False, 'height': 360}),
            (11, 'state', [], {'cur': 1, 'playing': True, 'list': True, 'rows': 'iAtt'}),
            (11.2, 'row', [0], {'cur': 0}),
            (14, 'state', [], {'playing': True, 'list': False, 'button': False, 'height': 360, 'rows': 'iQi'})]],
        'last played: music': [[
            (.5, 'play', [q], {}), (3, 'next', [], {'track': 1})], [
            (3.5, 'state', [], {'restored': True, 'playing': False, 'track': 1, 'pos': lambda p: 8 < p < 11, 'awake': False, 'sub': lambda x: x.startswith('Paused at')}),
            (4, 'add', [a2], {'cur': 0, 'playing': False}),
            (4.5, 'toggle', [], {'restored': False, 'playing': True, 'sub': lambda x: x.startswith('Resumed at')}),
            (6, 'play', [a10], {'items': ['Quartets (1974)', 'a10.flac', 'a2.flac'], 'cur': 1})]],
        'last played: film, then another file': [[
            (.5, 'play', [film], {}), (4, 'state', [], {'playing': True})], [
            (3.5, 'state', [], {'restored': True, 'playing': False, 'pos': lambda p: p > 1}),
            (4, 'play', [a2], {'items': ['a2.flac'], 'cur': 0})]],   # shown but not played: not kept
        'last played: finished': [[
            (.5, 'play', [a2], {}), (7.5, 'state', [], {'playing': False})], [
            (3.5, 'state', [], {'restored': True, 'playing': False, 'pos': 0})]],
        'last played: gone': [[
            (.5, 'play', [f'{t}/gone.flac'], {}), (3, 'state', [], {'playing': True})],
            lambda: os.remove(f'{t}/gone.flac'), [
            (2.5, 'state', [], {'items': [], 'hint': True, 'alert': False, 'restored': False}),
            (3, 'play', [a2], {}), (5, 'state', [], {'items': ['a2.flac'], 'playing': True, 'hint': False})]],
        'names and format': [[
            (.5, 'library', [f'{t}/films'], {}), (.7, 'section', [1], {}), (.9, 'library', [f'{t}/films'], {}),
            (1.2, 'play', [f'{t}/Songs (2024)/1.flac'], {}), (1.4, 'add', [f'{t}/Songs (2024)/2.flac'], {}),
            (3.5, 'state', [], {'names': ['Song 1', '2.flac'], 'bar': lambda b: b.startswith('Song 1 | Songs | Mono · FLAC · 48 kHz · '), 'sub': lambda x: x.startswith('Mono · FLAC')}),
            (3.6, 'next', [], {}), (5.5, 'state', [], {'names': ['Song 1', 'Song 2']}),   # one album, two names
            (5.6, 'play', [f'{t}/films/Little.Film.2001.1080p.mkv'], {}),
            (8.5, 'state', [], {'title': 'Little.Film.2001.1080p.mkv', 'bar': lambda b: b.startswith('Little Film | 2001 | Mono · AC-3 · ') and 'kb/s' in b}),
            (8.6, 'play', [f'{t}/set/Box/disc1'], {'title': 'Box · disc1'}), (11, 'state', [], {'title': 'Box · disc1', 'names': lambda n: 'Box · disc1' in n})]],
        'composers': [[
            (.5, 'library', [f'{t}/comp'], {}), (3, 'state', [], {'albums': ['List', 'Mixed', 'One']}),
            (3.1, 'page', [0], {'page': lambda p: 'Ada Bell' not in p and p.endswith('| A 0:04, B 0:04')}), (3.2, 'page', [-1], {}),
            (3.3, 'page', [1], {'page': lambda p: p.endswith('| Trio (Ada Bell) 0:16, I. Allegro 0:08, II. Largo 0:08, Song (Cy Fox) 0:08, Air (Cy Fox) 0:08')}),
            (3.5, 'open', [1, False], {}),
            (6, 'state', [], {'track': 0, 'rows': 'AWtttt', 'notes': '<null>|Ada Bell|<null>|<null>|Cy Fox · Q|Cy Fox', 'card': 'Trio · Ada Bell', 'composer': 'Ada Bell',
                              'bar': lambda b: b.startswith('I. Allegro | Trio · Ada Bell · P · Mixed | ')}),
            (6.2, 'row', [4], {}), (7, 'state', [], {'track': 2, 'card': 'Cy Fox', 'composer': 'Cy Fox'}),
            (7.2, 'open', [0, False], {}),   # names for the album only: not said of a track
            (10, 'state', [], {'track': 0, 'notes': lambda n: 'Ada Bell' not in n, 'card': '', 'composer': '', 'bar': lambda b: b.startswith('A | P · List | ')}),
            (10.2, 'play', [f'{t}/comp/One'], {}), (12.5, 'state', [], {'notes': lambda n: 'Ada Bell|<null>|<null>' in n, 'card': 'Ada Bell', 'composer': 'Ada Bell'}),
            (12.7, 'page', [-1], {}), (12.8, 'search', ['fox'], {'albums': ['List', 'Mixed'], 'hits': ['', '♪ Cy Fox']}),
            (13, 'search', ['fox air'], {'albums': ['Mixed'], 'hits': ['♪ Air']})]],
        'accents in file names': [[
            (.5, 'play', [f'{t}/accents/Été.flac'], {}), (3, 'state', [], {'rows': 'Att', 'names': ['Saisons'], 'cover': True}),
            (3.2, 'play', [f'{t}/accents/films/Fête.mkv'], {}), (6, 'state', [], {'playing': True, 'subs': 1})]],
        'notes go away': [[
            (.5, 'play', [bad, q], {}), (4, 'state', [], {'sub': lambda x: x.startswith('Skipped bad.mkv')}), (16, 'state', [], {'sub': lambda x: x.startswith('Mono · FLAC')})]],
        'first launch ever': [[(2, 'state', [], {'items': [], 'hint': True, 'alert': False})]],
    }


def shots(t, folder):
    """One launch that goes through the screens."""
    snap = lambda at, name, *player: (at, 'snap', [f'{folder}/{name}.png', *player], {})
    return [[(.5, 'library', [f'{t}/lib'], {}), (3, 'open', [1, False], {}), snap(6, 'music'),
             (6.2, 'resize', [700, 480], {}), snap(6.8, 'music-narrow'), (7, 'resize', [980, 640], {}),
             (7.2, 'page', [0], {}), snap(7.8, 'album-page'), (8, 'page', [-1], {}), (8.1, 'search', ['hiv'], {}), snap(8.6, 'search'), (8.8, 'search', [''], {}),
             (9, 'play', [f'{t}/Quartets (1974)'], {}), (9.2, 'add', [f'{t}/a2.flac'], {}), snap(12, 'player', 'player'),
             (12.2, 'section', [1], {}), (12.3, 'library', [f'{t}/films'], {}), (14.5, 'open', [0, False], {}), snap(17.5, 'movies'), snap(17.7, 'film', 'player'),
             (18, 'section', [0], {}), (18.2, 'library', [f'{t}/comp'], {}), (20.5, 'search', ['mixed'], {}), (20.7, 'open', [0, False], {}), (20.8, 'page', [0], {}), snap(23.5, 'composers-page'), snap(23.7, 'composers-player', 'player'),
             (23.8, 'library', [f'{t}/probs'], {}), (24, 'page', [-1], {}), (24.2, 'search', ['one'], {}), (24.4, 'page', [0], {}), snap(25, 'composers-line'),
             (25.02, 'library', [f'{t}/names'], {}), (25.04, 'page', [-1], {}), (25.06, 'search', ['duo'], {}), (28, 'page', [0], {}), snap(28.5, 'artist-page'),
             (28.6, 'name', [0, 1], {}), snap(29.4, 'artist-filter'), (29.5, 'resize', [700, 480], {}), snap(30.2, 'artist-filter-narrow'), (30.3, 'page', [1], {}), snap(31, 'artist-page-narrow'), (31.1, 'resize', [980, 640], {}), (31.2, 'page', [-1], {}), (31.3, 'all', [], {}),
             (31.32, 'library', [f'{t}/vers'], {}), (31.34, 'search', ['same'], {}), (33.4, 'page', [0], {}), (33.5, 'versions', [], {}), (34.2, 'snaplist', [f'{folder}/versions.tiff', '_versionList'], {}), snap(34.3, 'versions-page'),
             (34.4, 'versions', [], {}), (34.5, 'resize', [700, 480], {}), snap(35, 'versions-page-narrow'), (35.1, 'resize', [980, 640], {}), (35.2, 'page', [-1], {}),
             (35.4, 'search', [''], {}), (35.6, 'problems', [], {}), (36.6, 'snaplist', [f'{folder}/problems.tiff'], {}), snap(36.8, 'problems-window'),
             (37, 'problems', [], {}), (37.2, 'add', [f'{t}/a2.flac', f'{t}/a10.flac'], {}), (37.4, 'queue', [], {}), (38.2, 'snaplist', [f'{folder}/queue.tiff', '_queueList'], {})]]


def run_case(tmp, name, launches, exe, suite, verbose):
    """Returns the list of failures. All launches of a case share one set of settings."""
    out = []
    env = dict(os.environ, PLAYATMOS_VOLUME='0', PLAYATMOS_PREFS=suite)
    for nr, launch in enumerate(launches, 1):
        if callable(launch):
            launch()
            continue
        plan = [dict(n=i, at=at, do=do, args=args) for i, (at, do, args, _) in enumerate(launch)]
        plan.append(dict(n=-1, at=launch[-1][0] + .7, do='quit', args=[]))
        try:
            r = subprocess.run([exe], env=dict(env, QUEUETEST=json.dumps(plan)), capture_output=True, text=True, timeout=plan[-1]['at'] + 20)
        except subprocess.TimeoutExpired:
            out.append(f'launch {nr}: did not quit')
            continue
        if r.returncode:
            out.append(f'launch {nr}: exit status {r.returncode}')
        if 'WARNING: ThreadSanitizer' in r.stderr:
            out.append(f'launch {nr}: Thread Sanitizer: ' + re.search(r'SUMMARY.*', r.stderr)[0])
        states = {s['n']: s for s in (json.loads(l[3:]) for l in r.stderr.splitlines() if l.startswith('QT '))}
        for i, (at, do, _, expected) in enumerate(launch):
            if verbose:
                print(f'  {name}, launch {nr}, {at} s, {do}: {states.get(i)}')
            if i not in states:
                out.append(f'launch {nr}, {at} s, {do}: no answer')
                continue
            for k, want in expected.items():
                got = states[i][k]
                if not (want(got) if callable(want) else got == want):
                    out.append(f'launch {nr}, {at} s, {do}: {k} = {got!r}' + ('' if callable(want) else f', expected {want!r}'))
    subprocess.run(['defaults', 'delete', suite], capture_output=True)
    shutil.rmtree(os.path.join(tempfile.gettempdir(), suite), ignore_errors=True)   # the library's index
    plist = os.path.expanduser(f'~/Library/Preferences/{suite}.plist')
    if os.path.exists(plist):
        os.remove(plist)
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('-v', action='store_true')
    ap.add_argument('--no-tsan', action='store_true')
    ap.add_argument('--only', default='', help='only the cases whose name contains this')
    ap.add_argument('--main', default=f'{ROOT}/src/main.m')
    ap.add_argument('--shots', metavar='FOLDER', help='draw the screens instead of checking')
    o = ap.parse_args()
    if o.shots:
        o.no_tsan = True
        o.shots = os.path.abspath(o.shots)
        os.makedirs(o.shots, exist_ok=True)
    failed = 0
    with tempfile.TemporaryDirectory(prefix='queuetest') as tmp:
        tmp = os.path.realpath(tmp)
        with ThreadPoolExecutor(2) as ex:
            jobs = [ex.submit(build, tmp, o.main, not o.no_tsan), ex.submit(media, tmp)]
            for j in jobs:
                j.result()
        if o.shots:
            bad = run_case(tmp, 'shots', shots(tmp, o.shots), f'{tmp}/app', f'local.playatmos.queuetest{os.getpid()}.shots', o.v)
            print(*bad, *sorted(f for f in os.listdir(o.shots) if f.endswith('.png')), sep='\n')
            return 1 if bad else 0
        todo = [(n, c, f'{tmp}/app') for n, c in cases(tmp).items() if o.only in n]
        if not o.no_tsan:
            n = 'album, list, queue'
            todo.append((n + ' (Thread Sanitizer)', cases(tmp)[n], f'{tmp}/app_tsan'))
        with ThreadPoolExecutor(5) as ex:
            res = [(n, ex.submit(run_case, tmp, n, c, exe, f'local.playatmos.queuetest{os.getpid()}.{i}', o.v)) for i, (n, c, exe) in enumerate(todo)]
            for n, r in res:
                bad = r.result()
                failed += bool(bad)
                print(f'{"FAIL" if bad else "ok":5} {n}', *bad, sep='\n        ' if bad else '')
    print(f'{len(todo) - failed} of {len(todo)} cases passed')
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main())
