// Small FFmpeg helpers shared by the Segmenter's files (not used by the app itself).

#import <Foundation/Foundation.h>
#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>

// Small growable packet list
typedef struct { AVPacket **p; int n, cap; } PktList;
static inline void pl_push(PktList *l, AVPacket *pk) {
    if (l->n == l->cap) { l->cap = l->cap ? l->cap * 2 : 256; l->p = realloc(l->p, sizeof(AVPacket *) * l->cap); }
    l->p[l->n++] = pk;
}
static inline void pl_free(PktList *l) { for (int i = 0; i < l->n; i++) av_packet_free(&l->p[i]); free(l->p); *l = (PktList){0}; }

static inline int64_t pktTime(const AVPacket *p) { return p->pts != AV_NOPTS_VALUE ? p->pts : p->dts; }

// Container metadata strings: UTF-8 per spec, but older files (AVI) may carry Latin-1,
// where @(s) would give nil. Latin-1 decoding never fails.
static inline NSString *tagString(const char *s) {
    if (!s) return nil;
    return [NSString stringWithUTF8String:s] ?: [NSString stringWithCString:s encoding:NSISOLatin1StringEncoding];
}

static inline BOOL isAtmosTrueHD(const AVCodecParameters *p) {
    return p->codec_id == AV_CODEC_ID_TRUEHD && p->profile == AV_PROFILE_TRUEHD_ATMOS;
}

enum { kFrameBytes = 36 };   // one 7.1.4 frame as 24-bit PCM

