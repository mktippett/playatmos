// What a media file says about itself: tags and cover art for the audio-only window
// and Now Playing, and the plain-text report behind File ▸ Info.

#import <Foundation/Foundation.h>
#include <libavformat/avformat.h>

NS_ASSUME_NONNULL_BEGIN

/// Container tags and cover art; each nil when absent.
@interface FileTags : NSObject
@property (readonly, nullable) NSString *title, *artist, *album, *composer;
/// Over an album's tracks; the artist if there is no such tag (and the other way round).
@property (readonly, nullable) NSString *albumArtist;
/// Of the first release if the tags say so; not from the folder name (folderYear).
@property (readonly, nullable) NSString *year;
@property (readonly, nullable) NSString *label;   // see tagLabel
/// Encoded image: embedded, or an image file in the media file's folder if none is or if that one is named as a cover and not smaller.
@property (readonly, nullable) NSData *coverArt;
/// Name of that image file; nil when the cover is embedded or there is none.
@property (readonly, nullable) NSString *coverFile;
- (instancetype)initWithFormat:(AVFormatContext *)fmt path:(NSString *)path;
@end

/// The report for one file.  `video` and `audio` are the streams played (-1 if none),
/// `playing` the lines of its "Playing" section.
NSString *describeMediaFile(AVFormatContext *fmt, NSString *path, NSString *_Nullable coverFile, double duration,
                            int video, int audio, NSString *playing);

/// A file's "album_artist", "track" or "disc", also under the names FFmpeg leaves as they are (ALBUMARTIST in WavPack); nil if empty.
NSString *_Nullable commonTag(const AVFormatContext *fmt, const char *name);
/// The year in a file's tags: the original release if given, else the date.
NSString *_Nullable tagYear(const AVFormatContext *fmt);
/// The record label in a file's tags: LABEL, else ORGANIZATION, else PUBLISHER, which may be the shop.
NSString *_Nullable tagLabel(const AVFormatContext *fmt);
/// The year in an album folder's name, "Artist - Album (1984)"; of the folder above for "disc 2".
NSString *_Nullable folderYear(NSString *folder);

/// "cover.jpg", "Folder.png": such an image wins over an embedded one.
BOOL isCoverName(NSString *file);

/// Bits per second; 0 if the file doesn't say.
int64_t streamBitrate(const AVStream *st);

/// Seconds as h:mm:ss.
NSString *hms(double s);

NS_ASSUME_NONNULL_END
