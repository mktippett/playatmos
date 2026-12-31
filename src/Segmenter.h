// Segmenter: presents a Matroska (or any libavformat-readable) file as an
// HLS VOD presentation made of fragmented-MP4 segments, generated on demand
// by stream copy (no re-encoding of video or E-AC-3/AC-3/AAC audio).
//
// Why: on macOS only AVPlayer engages Apple's Dolby Atmos (E-AC-3 JOC)
// object renderer; AVSampleBufferAudioRenderer and AudioToolbox decode the
// 5.1 bed only.  AVPlayer cannot open MKV, so we hand it HLS instead.

#import <Foundation/Foundation.h>
#import "Tracks.h"

NS_ASSUME_NONNULL_BEGIN

@interface Segmenter : NSObject

/// `path` is a media file, or a folder of lossless tracks (WavPack, FLAC, WAV or DSF), which plays
/// as one gapless album with the tracks as chapters; their format may change between them.  So does an SACD disc image (.iso).
+ (nullable instancetype)segmenterWithPath:(NSString *)path error:(NSError **)error;
/// rear: the output device has rear speakers besides the side ones, so the back pair of quad goes there (else to the
/// surrounds, like any 5.1).
+ (nullable instancetype)segmenterWithPath:(NSString *)path rearSpeakers:(BOOL)rear error:(NSError **)error;

/// Human-readable description of the selected audio track, e.g. "E-AC-3 JOC (Dolby Atmos), passthrough".
@property (readonly) NSString *audioSummary;
@property (readonly) NSString *videoSummary;
/// YES when the selected audio is E-AC-3 with Atmos (JOC) and is passed through untouched.
@property (readonly) BOOL atmosPassthrough;
/// Language tag of the selected audio track (as in the file, e.g. "kor"), nil if untagged.
@property (readonly, nullable) NSString *audioLanguage;
/// YES when TrueHD Atmos is rendered by the Dolby Reference Player (continuous decode
/// from the start of the file; segments it hasn't reached yet carry the bed).
@property (readonly) BOOL drpRendering;
/// AVPlayer forward buffer to request (0 = AVPlayer's default).  With DRP a short one,
/// so segments fetched as bed stand-ins after a seek are soon followed by Atmos ones.
@property (readonly) double preferredForwardBuffer;
/// YES when a video track is played (attached cover pictures don't count).
@property (readonly) BOOL hasVideo;
@property (readonly) BOOL sendsPCM714;   // 12-channel PCM, which many output devices refuse
/// What is heard and what it comes from, the same everywhere in the app: "7.1.4 · WavPack · 96 kHz · 24-bit",
/// "7.1 → 5.1 · FLAC · 48 kHz · 24-bit", "Dolby Atmos · E-AC-3 · 768 kb/s".
/// Of an album whose format changes: one after the other, each once.
@property (readonly) NSString *audioBrief;
/// What is heard at this player time.
- (NSString *)audioBriefAt:(double)t;
/// Container tags (Matroska TITLE/ARTIST/ALBUM), nil when absent.
@property (readonly, nullable) NSString *title, *artist, *album;
/// For a file that is shown as an album (one with tracks); `artist` is for a single song.
@property (readonly, nullable) NSString *albumArtist;
/// The file's composer tag; nil for a folder album, whose tracks (`chapters`) have their own.
@property (readonly, nullable) NSString *composer;
/// From the tags, else the folder name.
@property (readonly, nullable) NSString *year;
/// Encoded cover image (attached picture or an image attachment), nil when absent.
@property (readonly, nullable) NSData *coverArt;
@property (readonly) NSUInteger segmentCount;
@property (readonly) double duration;
/// Player time 0 in the file's own time (s): AVPlayer counts from the first picture.  Subtitles need it;
/// `chapters` are already in player time.
@property (readonly) double timeOrigin;
/// YES for a folder played as an album, and for a disc image.
@property (readonly) BOOL isAlbum;
/// The media file; for a folder, its only track or the album's first one.
@property (readonly) NSString *mediaPath;
/// The container's chapters, or an album's tracks (empty if none).
@property (readonly) NSArray<MediaTrack *> *chapters;
/// Multi-line plain-text report: container, every stream, and what is being played.
/// Built once when the file is opened (safe to read from any thread).
@property (readonly) NSString *fileInfo;

- (NSString *)playlist;
/// For each stretch of one format, from 0 on; nearly always there is only one.
- (nullable NSData *)initializationSegment:(NSUInteger)stretch;
- (nullable NSData *)mediaSegment:(NSUInteger)index;

@end

NS_ASSUME_NONNULL_END
