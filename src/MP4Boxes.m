#import "MP4Boxes.h"

@implementation BoxWriter
- (instancetype)init { if ((self = [super init])) d = [NSMutableData data]; return self; }
- (void)u8:(uint8_t)v { [d appendBytes:&v length:1]; }
- (void)u32:(uint32_t)v { uint32_t b = CFSwapInt32HostToBig(v); [d appendBytes:&b length:4]; }
- (void)u64:(uint64_t)v { uint64_t b = CFSwapInt64HostToBig(v); [d appendBytes:&b length:8]; }
- (NSUInteger)begin:(const char *)type { NSUInteger at = d.length; [self u32:0]; [d appendBytes:type length:4]; return at; }
- (void)end:(NSUInteger)at { uint32_t sz = CFSwapInt32HostToBig((uint32_t)(d.length - at)); [d replaceBytesInRange:NSMakeRange(at, 4) withBytes:&sz]; }
- (void)patch32:(NSUInteger)at value:(uint32_t)v { uint32_t b = CFSwapInt32HostToBig(v); [d replaceBytesInRange:NSMakeRange(at, 4) withBytes:&b]; }
@end

// Find a child box of the given type inside [p, p+len).  Returns pointer to box start.
const uint8_t *findBox(const uint8_t *p, size_t len, const char *type, size_t *boxLen) {
    size_t o = 0;
    while (o + 8 <= len) {
        uint32_t sz = rd32(p + o);
        if (sz < 8 || o + sz > len) return NULL;
        if (memcmp(p + o + 4, type, 4) == 0) { *boxLen = sz; return p + o; }
        o += sz;
    }
    return NULL;
}

// 'hev1' sources carry VPS/SPS/PPS in-band and an hvcC with no parameter-set
// arrays; under 'hvc1' AVFoundation needs them in hvcC.  Extract them from the
// first keyframe and hand them to the muxer as Annex-B extradata (movenc
// converts that into a complete hvcC).
void fillHEVCParameterSets(AVCodecParameters *par, const AVPacket *key) {
    const uint8_t *x = par->extradata;
    BOOL hvcc = par->extradata_size >= 23 && x[0] == 1;
    if (!hvcc || x[22] != 0) return;            // Annex-B, or arrays already present
    int lenSize = (x[21] & 3) + 1;
    NSMutableData *annexb = [NSMutableData data];
    static const uint8_t sc[4] = {0, 0, 0, 1};
    for (int o = 0; o + lenSize <= key->size; ) {
        uint32_t n = 0;
        for (int i = 0; i < lenSize; i++) n = n << 8 | key->data[o + i];
        o += lenSize;
        if (n == 0 || o + (int)n > key->size) break;
        int type = (key->data[o] >> 1) & 0x3f;
        if (type >= 32 && type <= 34) { [annexb appendBytes:sc length:4]; [annexb appendBytes:key->data + o length:n]; }
        o += (int)n;
    }
    if (annexb.length == 0) return;
    av_freep(&par->extradata);
    par->extradata = av_mallocz(annexb.length + AV_INPUT_BUFFER_PADDING_SIZE);
    memcpy(par->extradata, annexb.bytes, annexb.length);
    par->extradata_size = (int)annexb.length;
}

// libavformat's mp4 muxer omits the JOC extension (flag_ec3_extension_type_a,
// complexity_index_type_a) from dec3 when the E-AC-3 stream has a dependent
// substream (7.1 bed).  Without it AVPlayer decodes the bed only.  Append it.
// The true complexity index (object count) lives in the bitstream's addbsi and
// is not exposed by libavformat; 16 (the value seen in 5.1-bed JOC streams and
// the maximum for streaming bitrates) is used.
static const uint32_t kContainerSkip[][2] = {   // box type, bytes before first child
    {'moov', 0}, {'trak', 0}, {'mdia', 0}, {'minf', 0}, {'stbl', 0}, {'stsd', 8}, {'ec-3', 28} };

static BOOL dec3HasJOCExtension(const uint8_t *b, uint32_t sz) {
    // payload: data_rate(13) num_ind_sub(3) then per substream 3 bytes (+1 if num_dep_sub>0)
    if (sz < 8 + 2) return YES;
    const uint8_t *p = b + 8; uint32_t len = sz - 8;
    int nind = (p[1] & 7) + 1; uint32_t need = 2;
    for (int i = 0; i < nind; i++) {
        if (need + 3 > len) return YES;
        int ndep = (p[need + 2] >> 1) & 0xF;
        need += ndep ? 4 : 3;
    }
    return len > need;
}

BOOL patchDec3(NSMutableData *buf, NSUInteger o, NSUInteger end) {
    while (o + 8 <= end) {
        uint8_t *d = buf.mutableBytes;
        uint32_t sz = rd32(d + o), type = rd32(d + o + 4);
        if (sz < 8 || o + sz > end) return NO;
        if (type == 'dec3') {
            if (dec3HasJOCExtension(d + o, sz)) return NO;
            static const uint8_t ext[2] = { 0x01, 16 };
            [buf replaceBytesInRange:NSMakeRange(o + sz, 0) withBytes:ext length:2];
            uint32_t nsz = CFSwapInt32HostToBig(sz + 2);
            [buf replaceBytesInRange:NSMakeRange(o, 4) withBytes:&nsz];
            return YES;
        }
        for (size_t i = 0; i < sizeof kContainerSkip / sizeof kContainerSkip[0]; i++) {
            if (type != kContainerSkip[i][0]) continue;
            if (patchDec3(buf, o + 8 + kContainerSkip[i][1], o + sz)) {
                uint32_t nsz = CFSwapInt32HostToBig(sz + 2);
                [buf replaceBytesInRange:NSMakeRange(o, 4) withBytes:&nsz];
                return YES;
            }
        }
        o += sz;
    }
    return NO;
}
