// Test harness.
//   atmostest dump <file> <outdir> [firstSeg] [nSegs]   write playlist/init/segments to disk
//   atmostest check <file> -                            one-line health check (no output files, no sound):
//       open, init segment, first/middle/last segment, audio decision, auto subtitles
//   atmostest info <file>                               print the File ▸ Info report
//   atmostest play <file> <seekSec> <seconds> [volume] [deviceUID]
//       serve via HLSServer, play with AVPlayer to the device, capture that
//       device's input (Loopback pass-through) and print per-channel RMS.
#import <AVFoundation/AVFoundation.h>
#import <Cocoa/Cocoa.h>
#import <CoreImage/CoreImage.h>
#import "../src/Library.h"
#import "../src/Segmenter.h"
#import "../src/HLSServer.h"
#import "../src/Subtitles.h"
#include "cap.h"
#include <libavutil/log.h>

static NSString *const kDefaultUID = @"com.rogueamoeba.Loopback::E4AEE21E-86E7-442F-AA27-80D2A5060FD2"; // "7.1.4"

int main(int argc, char **argv) { @autoreleasepool {
    if (argc < 3 || (argc < 4 && strcmp(argv[1], "info") && strcmp(argv[1], "tracks") && strcmp(argv[1], "library") && strcmp(argv[1], "movies"))) { fprintf(stderr, "usage: see source\n"); return 2; }
    setvbuf(stdout, NULL, _IONBF, 0);
    NSString *mode = @(argv[1]);
    // library|movies <index folder> [<folder to add> | -<folder to remove> | "" [<search> [<order>]]]: scan and list, for tools/librarytest.py
    if ([mode isEqualToString:@"library"] || [mode isEqualToString:@"movies"]) {
        Library *l = [[Library alloc] initWithDirectory:@(argv[2]) kind:[mode isEqualToString:@"movies"] ? LibraryMovies : LibraryMusic];
    l.tokenFile = [[@(argv[2]) stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"tmdb-token"];
        printf("known %lu\n", (unsigned long)l.albums.count);
        NSString *arg = argc > 3 ? @(argv[3]) : nil;
        if ([arg hasPrefix:@"-"]) [l removeRoot:[arg substringFromIndex:1]];
        else if (arg.length && ![arg hasPrefix:@"primary="] && ![arg hasPrefix:@"out="] && ![arg hasPrefix:@"back="] && ![l addRoot:arg]) printf("already there\n");
        // <what>=<path> instead of a folder: a choice of versions, made after the scan
        [l scan];
        while (l.scanning) [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        for (LibraryAlbum *a in l.albums) {
            if ([arg isEqualToString:[@"primary=" stringByAppendingString:a.paths[0]]]) [l makePrimary:a];
            if ([arg isEqualToString:[@"out=" stringByAppendingString:a.paths[0]]]) [l takeOut:a];
            if ([arg isEqualToString:[@"back=" stringByAppendingString:a.paths[0]]]) [l putBack:a];
        }
        for (NSString *r in l.roots) printf("root %s%s\n", r.UTF8String, [l isRootOffline:r] ? " offline" : "");
        for (LibraryAlbum *a in [l albumsMatching:argc > 4 ? @(argv[4]) : @"" within:nil order:argc > 5 ? atoi(argv[5]) : 0 descending:argc > 6 && atoi(argv[6])]) {
            printf("album %s | %s | %s | %lu | %.1f | %s | %s | %lu | %s%s\n", a.artist.UTF8String ?: "-", a.title.UTF8String, a.year.UTF8String ?: "-", (unsigned long)a.tracks.count,
                   a.duration, a.poster ? "poster" : a.thumb ? "cover" : "-", a.format.UTF8String ?: "-", (unsigned long)a.paths.count, a.paths[0].UTF8String, [l isOffline:a] ? " offline" : "");
            if (argc > 4) for (NSString *t in [a.tracks objectsAtIndexes:[a tracksMatching:@(argv[4])]]) printf("found %s\n", t.UTF8String);
            if (argc > 4) for (NSString *t in [a.tracks objectsAtIndexes:[a allTracksMatching:@(argv[4])]]) printf("marked %s\n", t.UTF8String);
            if ([l allVersionsOf:a].count > 1) for (LibraryAlbum *v in [l allVersionsOf:a])
                printf("version %s | %s | %s%s\n", a.paths[0].UTF8String, v.paths[0].UTF8String, v.details.UTF8String ?: "-", [l isTakenOut:v] ? " | out" : "");
            for (NSString *b in bookletsOf(a)) printf("booklet %s | %s\n", a.paths[0].UTF8String, b.UTF8String);
            NSMutableArray *facts = [NSMutableArray array];   // the year and labels, likewise
            for (LibraryFilter *f in [[l yearOf:a] ? @[[l yearOf:a]] : @[] arrayByAddingObjectsFromArray:[l labelsOf:a]])
                [facts addObject:[NSString stringWithFormat:@"%@ (%lu)", f.name, (unsigned long)[l albumsMatching:@"" within:f order:0 descending:NO].count]];
            printf("facts %s | %s | %s\n", a.title.UTF8String, a.label.UTF8String ?: "-", [facts componentsJoinedByString:@" + "].UTF8String);
            NSMutableArray *names = [NSMutableArray array];   // that can be clicked, and how many albums each shows
            for (LibraryFilter *f in [l artistsOf:a]) [names addObject:[NSString stringWithFormat:@"%@ (%lu)", f.name, (unsigned long)[l albumsMatching:@"" within:f order:0 descending:NO].count]];
            printf("names %s | %s\n", a.title.UTF8String, [names componentsJoinedByString:@" + "].UTF8String);
            NSMutableArray *by = [NSMutableArray array];   // composers, likewise; in brackets: which tracks are marked there
            for (LibraryFilter *f in [l composersIn:a.composerOfAll]) {
                NSMutableArray *shown = [NSMutableArray array];
                for (LibraryAlbum *x in [l albumsMatching:@"" within:f order:0 descending:NO]) {
                    NSMutableArray *n = [NSMutableArray array];
                    [[l tracksOf:x by:f] enumerateIndexesUsingBlock:^(NSUInteger i, BOOL *stop) { [n addObject:@(i + 1).stringValue]; }];
                    [shown addObject:n.count ? [NSString stringWithFormat:@"%@ [%@]", x.title, [n componentsJoinedByString:@" "]] : x.title];
                }
                [by addObject:[NSString stringWithFormat:@"%@ (%@)", f.name, [shown componentsJoinedByString:@", "]]];
            }
            printf("composed %s | %s\n", a.title.UTF8String, [by componentsJoinedByString:@" + "].UTF8String);
            for (LibraryAlbum *x in a.discs) printf("composers %s | %s | %s\n", x.paths[0].UTF8String, [x.composers componentsJoinedByString:@"/"].UTF8String, x.composer.UTF8String ?: "-");
            for (LibraryAlbum *x in a.discs) printf("starts %s | %s\n", x.paths[0].UTF8String, [[x.starts valueForKey:@"stringValue"] componentsJoinedByString:@" "].UTF8String);
        }
        for (LibraryProblem *p in l.problems) printf("problem %s\n", p.text.UTF8String);
        return 0;
    }
    if ([mode isEqualToString:@"info"]) {
        av_log_set_level(AV_LOG_QUIET);
        NSError *e;
        Segmenter *s = [Segmenter segmenterWithPath:@(argv[2]) rearSpeakers:getenv("REAR") != NULL error:&e];
        if (!s) { fprintf(stderr, "open failed: %s\n", e.localizedDescription.UTF8String); return 1; }
        printf("%s", s.fileInfo.UTF8String);
        return 0;
    }
    if ([mode isEqualToString:@"tracks"]) {   // cue sheet (given, or beside the file) or chapters
        av_log_set_level(AV_LOG_QUIET);
        NSError *e; NSString *p = @(argv[2]);
        BOOL isCue = [p.pathExtension.lowercaseString isEqualToString:@"cue"];
        CueSheet *c = isCue ? [CueSheet sheetWithPath:p error:&e] : nil;
        const BOOL image = [c.audioPath.pathExtension.lowercaseString isEqualToString:@"iso"];   // the Segmenter reads the sheet
        Segmenter *s = isCue && !c ? nil : [Segmenter segmenterWithPath:c && !image ? c.audioPath : p error:&e];
        if (image) c = nil;
        if (s && !isCue && !s.isAlbum) c = [CueSheet sheetBesideAudio:s.mediaPath];
        if (!s) { fprintf(stderr, "open failed: %s\n", e.localizedDescription.UTF8String); return 1; }
        printf("audio %s\n", (c ? c.audioPath : p).lastPathComponent.UTF8String);
        if (c) printf("cue %s | %s | %s\n", c.path.lastPathComponent.UTF8String, c.performer.UTF8String ?: "-", c.title.UTF8String ?: "-");
        for (MediaTrack *t in c ? c.tracks : s.chapters)
            printf("%2d  %10.3f  %s%s%s%s%s\n", t.number, t.start, t.title.UTF8String, t.performer ? "  — " : "", t.performer.UTF8String ?: "",
                   t.composer ? "  composer: " : "", t.composer.UTF8String ?: "");
        return 0;
    }
    NSError *err;
    NSDate *t0 = [NSDate date];
    if ([mode isEqualToString:@"check"]) {
        av_log_set_level(AV_LOG_QUIET);
        Segmenter *s = [Segmenter segmenterWithPath:@(argv[2]) rearSpeakers:getenv("REAR") != NULL error:&err];
        double topen = -t0.timeIntervalSinceNow;
        if (!s) { printf("FAIL\topen\t%.2f\t%s\n", topen, err.localizedDescription.UTF8String); return 1; }
        NSUInteger n = s.segmentCount, ks[3] = { 0, n / 2, n ? n - 1 : 0 };
        NSMutableString *segs = [NSMutableString string]; BOOL bad = NO;
        for (int i = 0; i < 3; i++) {
            NSDate *ts = [NSDate date];
            NSData *d = [s mediaSegment:ks[i]];
            if (d.length < 1000) bad = YES;
            [segs appendFormat:@"%s%lu:%.0fKB/%.2fs", i ? " " : "", (unsigned long)ks[i], d.length / 1024.0, -ts.timeIntervalSinceNow];
        }
        Subtitles *sub = [[Subtitles alloc] initWithPath:@(argv[2])];
        SubtitleTrack *auto_ = [sub autoTrackForAudioLanguage:s.audioLanguage];
        [sub stop];
        printf("%s\topen=%.2fs\tsegs=%lu\t%s\tvideo=%s\taudio=%s\taudioLang=%s\tsubs=%lu\tauto=%s\n", bad ? "FAIL" : "OK", topen,
               (unsigned long)n, segs.UTF8String, s.videoSummary.UTF8String ?: "-", s.audioSummary.UTF8String,
               s.audioLanguage.UTF8String ?: "-", (unsigned long)sub.tracks.count, auto_.label.UTF8String ?: "off");
        return bad;
    }
    Segmenter *s = [Segmenter segmenterWithPath:@(argv[2]) rearSpeakers:getenv("REAR") != NULL error:&err];
    if (!s) { fprintf(stderr, "open failed: %s\n", err.localizedDescription.UTF8String); return 1; }
    printf("open %.2fs  segments %lu  duration %.1fs\nvideo: %s\naudio: %s\n", -t0.timeIntervalSinceNow,
           (unsigned long)s.segmentCount, s.duration, s.videoSummary.UTF8String, s.audioSummary.UTF8String);

    if ([mode isEqualToString:@"dump"]) {
        NSString *dir = @(argv[3]);
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSUInteger first = argc > 4 ? atoi(argv[4]) : 0, n = argc > 5 ? atoi(argv[5]) : 3;
        // Playlist restricted to the dumped segments so ffprobe/ffmpeg can read the set.
        NSArray *lines = [s.playlist componentsSeparatedByString:@"\n"];
        NSMutableString *pl = [NSMutableString string]; NSUInteger seg = 0; BOOL inSeg = NO;
        for (NSUInteger i = 0; i < lines.count; i++) {
            NSString *L = lines[i];
            if ([L hasPrefix:@"#EXTINF"]) { inSeg = seg >= first && seg < first + n; if (inSeg) [pl appendFormat:@"%@\n", L]; continue; }
            if ([L hasPrefix:@"seg"]) { if (inSeg) [pl appendFormat:@"%@\n", L]; seg++; continue; }
            if (L.length) [pl appendFormat:@"%@\n", L];
        }
        [pl writeToFile:[dir stringByAppendingPathComponent:@"index.m3u8"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
        NSData *init;
        for (NSUInteger i = 0; (init = [s initializationSegment:i]); i++)
            [init writeToFile:[dir stringByAppendingPathComponent:i ? [NSString stringWithFormat:@"init%lu.mp4", (unsigned long)i] : @"init.mp4"] atomically:YES];
        for (NSUInteger k = first; k < first + n && k < s.segmentCount; k++) {
            NSDate *ts = [NSDate date];
            NSData *d = [s mediaSegment:k];
            printf("seg%lu %lu bytes %.3fs\n", (unsigned long)k, (unsigned long)d.length, -ts.timeIntervalSinceNow);
            [d writeToFile:[dir stringByAppendingPathComponent:[NSString stringWithFormat:@"seg%lu.m4s", (unsigned long)k]] atomically:YES];
        }
        return 0;
    }

    double seek = atof(argv[3]), dur = argc > 4 ? atof(argv[4]) : 8;
    float vol = argc > 5 ? atof(argv[5]) : 0.03f;
    NSString *uid = argc > 6 ? @(argv[6]) : kDefaultUID;
    HLSServer *srv = [[HLSServer alloc] initWithSegmenter:s];
    if (![srv start:&err]) { fprintf(stderr, "server failed\n"); return 1; }
    AVPlayer *p = [AVPlayer playerWithURL:srv.playlistURL];
    if (s.preferredForwardBuffer > 0) p.currentItem.preferredForwardBufferDuration = s.preferredForwardBuffer;
    p.audioOutputDeviceUniqueID = uid; p.volume = vol;
    NSDate *wait0 = [NSDate date];
    while (p.currentItem.status == AVPlayerItemStatusUnknown && -wait0.timeIntervalSinceNow < 10) [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    if (p.currentItem.status == AVPlayerItemStatusUnknown) {
        fprintf(stderr, "item still not ready after 10 s\n");
        for (AVPlayerItemErrorLogEvent *e in p.currentItem.errorLog.events) fprintf(stderr, "  errorlog: %ld %s %s\n", (long)e.errorStatusCode, e.errorDomain.UTF8String, e.errorComment.UTF8String);
        for (AVPlayerItemAccessLogEvent *e in p.currentItem.accessLog.events) fprintf(stderr, "  accesslog: uri %s\n", e.URI.UTF8String);
        return 1;
    }
    if (p.currentItem.status != AVPlayerItemStatusReadyToPlay) { fprintf(stderr, "item failed: %s\n", p.currentItem.error.description.UTF8String); return 1; }
    for (AVPlayerItemTrack *t in p.currentItem.tracks)
        for (id fd in t.assetTrack.formatDescriptions) {
            size_t n = 0; const AudioFormatListItem *fl = CMAudioFormatDescriptionGetFormatList((__bridge CMAudioFormatDescriptionRef)fd, &n);
            for (size_t i = 0; fl && i < n / sizeof *fl; i++) { UInt32 f = CFSwapInt32HostToBig(fl[i].mASBD.mFormatID); printf("  format list: %.4s %u ch\n", (char *)&f, fl[i].mASBD.mChannelsPerFrame); }
        }
    __block BOOL seeked = NO;
    [p seekToTime:CMTimeMakeWithSeconds(seek, 600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(BOOL f) { seeked = YES; }];
    while (!seeked) [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    AVPlayerItemVideoOutput *vo = [[AVPlayerItemVideoOutput alloc] initWithPixelBufferAttributes:@{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)}];
    [p.currentItem addOutput:vo];
    __block int frames = 0; __block double firstT = -1, lastT = -1; __block size_t w = 0, h = 0;
    NSTimer *tm = [NSTimer scheduledTimerWithTimeInterval:1/120.0 repeats:YES block:^(NSTimer *t) {
        CMTime it = [vo itemTimeForHostTime:CACurrentMediaTime()];
        if (![vo hasNewPixelBufferForItemTime:it]) return;
        CVPixelBufferRef pb = [vo copyPixelBufferForItemTime:it itemTimeForDisplay:NULL];
        if (pb && getenv("FLASH")) {   // report frames whose centre is bright (timing test)
            CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
            const uint8_t *px = CVPixelBufferGetBaseAddress(pb);
            size_t bpr = CVPixelBufferGetBytesPerRow(pb), ph = CVPixelBufferGetHeight(pb), pw = CVPixelBufferGetWidth(pb);
            if (px && px[(ph / 2) * bpr + (pw / 2) * 4 + 1] > 128) printf("FLASH frame shown at item time %.4f\n", CMTimeGetSeconds(it));
            CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
        }
        static BOOL saved = NO;   // FRAME=<png>: save the frame shown ~1 s into playback
        if (pb && getenv("FRAME") && !saved && frames == 24) {
            saved = YES;
            CIImage *ci = [CIImage imageWithCVPixelBuffer:pb];
            NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCIImage:ci];
            [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:@(getenv("FRAME")) atomically:YES];
        }
        if (pb) { frames++; w = CVPixelBufferGetWidth(pb); h = CVPixelBufferGetHeight(pb); if (firstT < 0) firstT = CMTimeGetSeconds(it); lastT = CMTimeGetSeconds(it); CVPixelBufferRelease(pb); }
    }];
    if (getenv("CAP_SERIES")) gSeries = 0;
    capStart(uid, 12);
    [p play];
    NSDate *start = [NSDate date];
    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:dur]];
    double wall = -start.timeIntervalSinceNow, media = CMTimeGetSeconds(p.currentTime) - seek;
    [p pause]; [tm invalidate];
    printf("video frames %d (%zux%zu) item time %.2f..%.2f => %.2f fps\n", frames, w, h, firstT, lastT, frames > 1 ? (frames - 1) / (lastT - firstT) : 0);
    printf("after seek to %.1f: played %.2fs media in %.2fs wall; stalls? %s; item err %s\n", seek, media, wall,
           p.currentItem.isPlaybackBufferEmpty ? "buffer empty" : "no",
           p.currentItem.error ? p.currentItem.error.description.UTF8String : "none");
    AVPlayerItemErrorLog *el = p.currentItem.errorLog;
    for (AVPlayerItemErrorLogEvent *e in el.events) printf("  errorlog: %ld %s\n", (long)e.errorStatusCode, e.errorComment.UTF8String);
    capReport();
    [srv stop];
    return 0;
}}
