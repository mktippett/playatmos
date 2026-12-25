// What a media file says about itself: tags and cover art for the audio-only window
// and Now Playing, and the plain-text report behind File ▸ Info.

#import <Foundation/Foundation.h>
#include <libavformat/avformat.h>

NS_ASSUME_NONNULL_BEGIN

/// Container tags and cover art; each nil when absent.
@interface FileTags : NSObject
@property (readonly, nullable) NSString *title, *artist, *album;
/// Encoded image: embedded, or else an image file in the media file's folder.
@property (readonly, nullable) NSData *coverArt;
/// Name of that image file; nil when the cover is embedded or there is none.
@property (readonly, nullable) NSString *coverFile;
- (instancetype)initWithFormat:(AVFormatContext *)fmt path:(NSString *)path;
@end

/// The report for one file.  `video` and `audio` are the streams played (-1 if none),
/// `playing` the lines of its "Playing" section.
NSString *describeMediaFile(AVFormatContext *fmt, NSString *path, NSString *_Nullable coverFile, double duration,
                            int video, int audio, NSString *playing);

/// Seconds as h:mm:ss.
NSString *hms(double s);

NS_ASSUME_NONNULL_END
