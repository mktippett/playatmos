// An SACD disc image (.iso) as one album: finds the multichannel area (else the stereo one), its tracks
// and text, and turns any stretch of its DSD into 88.2 kHz PCM.  FFmpeg has no reader for these images,
// but decodes their audio.  Layout of the disc: docs/internals.md.

#import <Foundation/Foundation.h>
#import "Tracks.h"
#include <libavformat/avformat.h>

NS_ASSUME_NONNULL_BEGIN

@interface SACDisc : NSObject
/// By its name only; discAtPath: tells whether it is an SACD.
+ (BOOL)isImage:(NSString *)path;
/// Returns nil with `*message` set if it can't be played.
+ (nullable instancetype)discAtPath:(NSString *)path message:(NSString *_Nullable *_Nonnull)message;
@property (readonly, nullable) NSString *title, *artist;
@property (readonly, nullable) NSString *year;    // of the disc, not of the recording
@property (readonly) NSArray<MediaTrack *> *tracks;
/// The tracks as shown: with the names of the cue sheet, if there is one. `artist`: the album's, not repeated for its tracks.
- (NSArray<MediaTrack *> *)tracksNamedBy:(nullable CueSheet *)sheet artist:(nullable NSString *)artist;
/// Part of what describes the disc could not be read, though it is there: another area or no names may have been taken.
@property (readonly) BOOL readFailed;
@property (readonly) int channels;                // 2, 5 or 6
@property (readonly) BOOL compressed;             // DST
@property (readonly) BOOL otherArea;              // the disc also has a stereo area, which isn't played
/// The album from the start of the first track, in samples at `rate`.
@property (readonly) int64_t samples;
@property (readonly) int rate;
/// A stand-in for an opened file: one audio stream in the format of what pcmFrom: delivers, and the disc's tags.
/// It has no demuxer, so no packets can be read from it.  Free with avformat_free_context.
- (AVFormatContext *_Nullable)newFormat;
/// Samples [n0, n1), 32-bit planar, as stereo or 5.1 (FL FR FC LFE BL BR); free with freePCM.  Always the full
/// count: what can't be read or decoded is silent, and `*missing` is then YES.
- (int32_t *_Nullable *_Nullable)pcmFrom:(int64_t)n0 to:(int64_t)n1 missing:(BOOL *)missing;
@end

NS_ASSUME_NONNULL_END
