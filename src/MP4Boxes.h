// MP4 box helpers for the segment writer: a box writer, a box finder, and two repairs of
// what libavformat's mp4 muxer produces (HEVC parameter sets, the JOC flag in dec3).

#import <Foundation/Foundation.h>
#include <libavcodec/avcodec.h>

NS_ASSUME_NONNULL_BEGIN

// Big-endian box writer
@interface BoxWriter : NSObject { @public NSMutableData *d; }
- (void)u8:(uint8_t)v;
- (void)u32:(uint32_t)v;
- (void)u64:(uint64_t)v;
- (NSUInteger)begin:(const char *)type;   // returns the box's offset, for end:
- (void)end:(NSUInteger)at;
- (void)patch32:(NSUInteger)at value:(uint32_t)v;
@end

static inline uint32_t rd32(const uint8_t *p) { return (uint32_t)p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3]; }

/// Find a child box of the given type inside [p, p+len).  Returns pointer to box start.
const uint8_t *_Nullable findBox(const uint8_t *p, size_t len, const char *type, size_t *boxLen);

/// Fill an empty hvcC from the parameter sets in the first keyframe.
void fillHEVCParameterSets(AVCodecParameters *par, const AVPacket *key);

/// Add the missing JOC extension to dec3, searching boxes in [o, end).  YES if it was added (2 bytes).
BOOL patchDec3(NSMutableData *buf, NSUInteger o, NSUInteger end);

NS_ASSUME_NONNULL_END
