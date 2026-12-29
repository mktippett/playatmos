// DSD, the one-bit sound of SACDs and .dsf files, as PCM of 88.2 kHz (96 kHz for the rare DSD of the 48 kHz family).
// The filter is shared with SACD.m.  How it works and what was measured: docs/internals.md.

#import <Foundation/Foundation.h>
#include <libavformat/avformat.h>

NS_ASSUME_NONNULL_BEGIN

// FFmpeg turns 8 bits into one sample; of `dec` such samples (4 for DSD64) dsdToPCM makes one.
enum { kDSDDelay = 5 };   // of FFmpeg's DSD filter, in its output samples (measured: 5.06)
/// How far the filter reaches to both sides of a sample.
static inline int dsdReach(int dec) { return 32 * dec - 1; }
/// n samples, 24 bits in the upper part of 32.  `in` is dsdReach(dec) samples before the position of the first one.
/// Every sample comes from the same calculation, so stretches made separately join exactly.
void dsdToPCM(const float *in, int dec, int64_t n, int32_t *out);

/// What the header of a .dsf file says.
typedef struct {
    int channels, type;     // type: which speakers, see dsfDescribe
    int bitRate;            // of one channel: 2822400 for DSD64; 0: not a .dsf file
    int64_t bytes;          // of one channel
    BOOL msb;               // the first bit is the highest one
} DSFInfo;

BOOL isDSF(NSString *path);   // by its name
/// NO if the file can't be read or isn't one that can be played.
BOOL readDSF(NSString *path, DSFInfo *info);
/// 64 for DSD64
int dsdMultiple(int bitRate);
/// Sample rate of the PCM made of it, and the number of samples in so many bytes of a channel.
int dsdRate(int bitRate);
int64_t dsdSamples(int bitRate, int64_t bytes);
/// Makes an opened .dsf file describe the PCM that DSDStream delivers.  Read no packets from it.
void dsfDescribe(AVFormatContext *fmt, const DSFInfo *info);

/// One .dsf file, or several of the same format as one unbroken stretch of bits, so that nothing is heard where
/// a recording was cut into tracks.
@interface DSDStream : NSObject
/// `infos` holds one DSFInfo for each path.
- (nullable instancetype)initWithPaths:(NSArray<NSString *> *)paths infos:(const DSFInfo *)infos;
@property (readonly) int64_t samples;
@property (readonly) int rate;
/// Samples [n0, n1), 32-bit planar, each channel in its place in `layout`; free with freePCM.  Always the full count:
/// what can't be read is silent, and `*missing` is then YES.
- (int32_t *_Nullable *_Nullable)pcmFrom:(int64_t)n0 to:(int64_t)n1 layout:(const AVChannelLayout *)layout missing:(BOOL *)missing;
@end

NS_ASSUME_NONNULL_END
