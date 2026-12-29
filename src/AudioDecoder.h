// Decoding of audio AVPlayer can't take as it is (TrueHD, DTS, FLAC, WavPack, PCM...), exact
// to the sample.  Shared by the Segmenter (a file's audio track) and by an album's tracks.

#import <Foundation/Foundation.h>
#import "Packets.h"

NS_ASSUME_NONNULL_BEGIN

// How far before a segment's start to seek, so interleaved audio that
// precedes the video keyframe in the file is not missed.
static const int64_t kSeekMarginUs = 2000000;
// Decoded audio is trimmed to the sample afterwards, so packets are collected with
// decoder pre-roll before the wanted time and a margin past its end.
static const int64_t kDecodePrerollUs = 1000000;
static const int64_t kDecodeMarginUs = 200000;

/// Which packets of an audio stream to keep: those with times in [from, to), microseconds.
typedef struct {
    int64_t from, to;
    BOOL keepUntimed;   // also keep packets without a time that follow a kept one (see takeAudio)
    BOOL inside;        // the last packet with a time was kept
    BOOL done;          // a packet at or past `to` was seen
    int64_t next;       // its time (stream time base), else AV_NOPTS_VALUE
} AudioWindow;

/// Add a copy of `pk` to `out` if the window wants it.
void takeAudio(AudioWindow *w, const AVPacket *pk, AVRational tb, PktList *out);

/// Seek so that reading `stream` on continues from at or before `ts` (its time base), or from the
/// start of the file if that fails.  `audio` is the audio stream (-1 if none), for WavPack files.
void seekBefore(AVFormatContext *fmt, NSString *path, int stream, int audio, int64_t ts);

/// Free the result of -decode:... or of an album.
void freePCM(int32_t *_Nullable *_Nullable pcm, int nch);

/// Does the stream carry height channels that go to AVPlayer as 7.1.4?  If so `*lay` says where each of its
/// channels plays: 7.1.4 as labeled; 12 channels without labels are taken to be in film order (sides before
/// backs, as Dolby's tools and 2L write them); the surrounds of 5.1.4 play at the sides, the backs are silent.
BOOL heightLayout(const AVCodecParameters *p, AVChannelLayout *lay);
/// "Stereo", "5.1", "7.1.4"
NSString *layoutBrief(const AVChannelLayout *l);

/// Decodes one stream to 32-bit planar samples in the layout sent to AVPlayer.
@interface AudioDecoder : NSObject
/// `st` must outlive the decoder.  as714: always output 7.1.4 (channels the source lacks are silent).
/// rearQuad: the back pair of quad is to play from rear speakers, so quad stays as it is instead of becoming 5.1.
/// On failure returns nil and sets `*message`.
+ (nullable instancetype)decoderForStream:(const AVStream *)st as714:(BOOL)as714 rearQuad:(BOOL)rearQuad message:(NSString *_Nullable *_Nonnull)message;
@property (readonly) int rate;
/// Output layout: mono, stereo, 5.1, 7.1.4 or quad.
@property (readonly) const AVChannelLayout *layout NS_RETURNS_INNER_POINTER;
/// The output is 7.1.4: DRP's, or a source with heights (see heightLayout), which ALAC could not carry.
@property (readonly) BOOL is714;
/// The output is quad with its back pair labeled as rear speakers, which ALAC could not say either.
@property (readonly) BOOL isQuad;
/// 7.1.4 or quad: sent to AVPlayer as 24-bit PCM instead of ALAC.
@property (readonly) BOOL isPCM;
- (BOOL)hasSameOutputAs:(AudioDecoder *)other;
/// Decode `raw` to exactly the samples [n0, n1) of the source's own timeline (fewer at its end;
/// gaps are padded with silence).  eof: `raw` runs to the end of the file.  NULL on failure.
- (int32_t *_Nullable *_Nullable)decode:(PktList *)raw eof:(BOOL)eof from:(int64_t)n0 to:(int64_t)n1 count:(size_t *)count;
@end

NS_ASSUME_NONNULL_END
