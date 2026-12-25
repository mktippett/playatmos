// Read-error test (built and run by tools/ioerrtest.sh): makes reads of the media file fail
// with EIO, as a network share in trouble does, and compares what is served with a clean run.
// Offline and silent.  Built twice from this file: with -DINJECT as the library that
// replaces read(), and as the test program.
#include <unistd.h>
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/stat.h>

#ifdef INJECT
// Fails `inj_count` reads of file `inj_ino` after `inj_skip` good ones.  The test asks for segments
// on the main thread; the DRP feeder has its own, so inj_feeder picks which of them is hit.
_Atomic long inj_skip, inj_count, inj_hits, inj_reads; _Atomic ino_t inj_ino; _Atomic int inj_feeder;
static ssize_t myRead(int fd, void *b, size_t n) {
    struct stat st;
    if (inj_ino && pthread_main_np() == !inj_feeder && !fstat(fd, &st) && st.st_ino == inj_ino) {
        inj_reads++;
        if (inj_skip > 0) inj_skip--;
        else if (inj_count > 0) { inj_count--; inj_hits++; errno = EIO; return -1; }
    }
    return read(fd, b, n);
}
__attribute__((used, section("__DATA,__interpose"))) static struct { const void *new, *old; } ip = { (void *)myRead, (void *)read };
#else
#import "Segmenter.h"
#include <libavutil/log.h>
extern _Atomic long inj_skip, inj_count, inj_hits, inj_reads; extern _Atomic ino_t inj_ino; extern _Atomic int inj_feeder;

static Segmenter *openFile(NSString *p) {
    NSError *e; Segmenter *s = [Segmenter segmenterWithPath:p error:&e];
    if (!s) { printf("open failed: %s\n", e.localizedDescription.UTF8String); exit(2); }
    return s;
}

// Single errors and outages while a segment is read: a single error must not show; after an
// outage the segment must be read again (not come from the cache) and be complete.
static int segments(NSString *p) {
    Segmenter *clean = openFile(p);
    BOOL conv = [clean.videoSummary containsString:@"re-encode"];   // not bit-exact: compare sizes
    BOOL (^same)(NSData *, NSData *) = ^BOOL(NSData *a, NSData *r) {
        return conv ? labs((long)a.length - (long)r.length) < (long)r.length * 3 / 100 : [a isEqual:r];
    };
    NSUInteger k = clean.segmentCount / 2; int bad = 0;
    inj_reads = 0;
    NSData *ref = [clean mediaSegment:k]; long total = inj_reads;
    for (int m = 0; m < 2; m++) for (int f = 0; f < 5; f++) {
        Segmenter *s = openFile(p);
        inj_hits = 0; inj_skip = total * f / 5; inj_count = m ? 1000000 : 1;
        NSData *a = [s mediaSegment:k]; long h = inj_hits; inj_count = inj_skip = 0;
        NSData *b = [s mediaSegment:k];   // the share works again
        inj_reads = 0; [s mediaSegment:k]; BOOL cached = inj_reads == 0;
        BOOL ok = h > 0 && same(b, ref) && cached && (m || same(a, ref));
        bad += !ok;
        printf("  %s  segment %lu, %s at %d%% (%ld failed reads): %lu of %lu bytes, then %s\n", ok ? "ok " : "BAD", (unsigned long)k,
               m ? "outage" : "one error", f * 20, h, (unsigned long)a.length, (unsigned long)ref.length, same(b, ref) ? "complete" : "INCOMPLETE");
    }
    return bad;
}

// Errors in the DRP feeder: a short one must not show at all; after a longer one (the bed may
// play meanwhile) Atmos must come back, still sample-exact.
static int drp(NSString *p, long n) {   // n = failed reads in a row
    enum { kSegs = 20 };
    inj_feeder = 1;
    BOOL ok = NO; NSMutableArray<NSData *> *ref = [NSMutableArray array];
    @autoreleasepool {
        Segmenter *c = openFile(p);
        if (!c.drpRendering) { printf("  (no DRP rendering: feeder not tested)\n"); return 0; }
        inj_reads = 0;
        for (NSUInteger k = 0; k < MIN(kSegs, c.segmentCount); k++) [ref addObject:[c mediaSegment:k]];
    }
    @autoreleasepool {
        inj_hits = 0; inj_skip = 400; inj_count = n;
        Segmenter *s = openFile(p);
        int diff = 0; double slow = 0;
        for (NSUInteger k = 0; k < ref.count; k++) {
            NSDate *t = [NSDate date];
            if (![[s mediaSegment:k] isEqual:ref[k]]) diff++;
            slow = MAX(slow, -t.timeIntervalSinceNow);
        }
        BOOL back = NO; NSDate *t = [NSDate date];
        while (!(back = [[s mediaSegment:ref.count - 1] isEqual:ref.lastObject]) && -t.timeIntervalSinceNow < 12) usleep(500000);
        long h = inj_hits; inj_count = inj_skip = 0;
        ok = h == n && back && (n > 3 || diff == 0);
        printf("  %s  DRP feeder, %ld of %ld reads failed: %d of %lu segments not Atmos, slowest %.1f s, Atmos %s\n", ok ? "ok " : "BAD", h, n,
               diff, (unsigned long)ref.count, slow, back ? "at the end" : "LOST");
    }
    return !ok;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IOLBF, 0);
        av_log_set_level(AV_LOG_QUIET);
        NSString *p = @(argv[2]); struct stat st;
        if (stat(argv[2], &st)) { perror(argv[2]); return 2; }
        inj_ino = st.st_ino;
        int bad = strncmp(argv[1], "drp", 3) ? segments(p) : drp(p, atol(argv[1] + 3));
        return bad != 0;
    }
}
#endif
