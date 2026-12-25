// Dolby Reference Player (optional, never bundled)
//
// DRP ships Dolby's TrueHD/Atmos decoder as GStreamer plugins plus its own
// gst-launch-1.0.  Its binaries are x86_64, so it runs as a separate process
// (under Rosetta), reading TrueHD on stdin and writing PCM on stdout.
// PLAYATMOS_DRP=0 disables it; PLAYATMOS_DRP=<path to the .app> overrides the location.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Path of the installed Dolby Reference Player, nil if there is none (or it is disabled).
NSString *_Nullable findDRP(void);

// DRPStream: one continuous DRP decode of a file's TrueHD track.  DRP renders the
// Atmos (16-channel) presentation only when decoding from the stream's first access
// unit: it refuses every later major sync (tested: none of 1,124 in two minutes of
// music), and splicing the stream's start onto a later point gives digital silence.
// So one process decodes from the start, at ~27x real time, into a window of 7.1.4
// PCM around the most recently requested position.  Requests the window can't serve
// soon (a seek far ahead, or back past the window, which restarts the decode from
// the start) get nil, and the caller serves the bed instead.
@interface DRPStream : NSObject
- (instancetype)initWithApp:(NSString *)app path:(NSString *)path stream:(int)st firstFrame:(int64_t)p0;
/// 24-bit 7.1.4 frames (FFmpeg order) for [n0, n1), n1 = INT64_MAX for "to the end".
/// Waits up to `timeout` s for the decoder; nil when they aren't available.
- (nullable NSData *)framesFrom:(int64_t)n0 to:(int64_t)n1 wait:(double)timeout;
- (void)stop;
/// The decoder ended without producing any audio (DRP or Rosetta unusable).
@property (readonly) BOOL failed;
@end

NS_ASSUME_NONNULL_END
