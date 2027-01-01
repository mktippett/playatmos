// The list of what plays: earlier items, the open item's tracks, and the queue behind it.
// Only shows rows and reports clicks; main.m builds the rows and does the playing.

#import <Cocoa/Cocoa.h>

@class LibraryFilter;

NS_ASSUME_NONNULL_BEGIN

/// Something the user opened or queued: a file, a folder or a cue sheet.
@interface QueueItem : NSObject
@property (readonly) NSURL *url;
@property (copy) NSString *name;                 // from the file name, until it has been opened
@property (copy, nullable) NSString *problem;    // why it couldn't be opened
- (instancetype)initWithURL:(NSURL *)url;
@end

typedef NS_ENUM(NSInteger, ListRowKind) {
    ListRowItem,      // an item without visible tracks (played, queued, or a single song)
    ListRowAlbum,     // heading: the open item, its tracks follow
    ListRowWork,      // heading: a work, its movements follow
    ListRowTrack,
    ListRowQueue,     // heading: the queued items follow
    ListRowSection,   // heading: any other part of the queue
};

@interface ListRow : NSObject
@property ListRowKind kind;
@property (copy) NSString *title, *detail;       // detail: a time or total, at the right
@property (copy, nullable) NSString *number, *note;   // note: after the title, in gray
@property (copy, nullable) NSArray<LibraryFilter *> *links;   // names in the note that can be clicked, on an album's page; may be empty
@property (nullable) QueueItem *item;            // the item this row is or belongs to
@property NSUInteger track;                      // ListRowTrack: index of the track
@property NSUInteger disc;                       // on an album's page: which disc of the set
@property BOOL inWork;                           // a movement, under its work's heading: indented. Other tracks beside works are works themselves and look like them
@property BOOL playing, past;                    // past: an item before the open one
@property BOOL found;                            // by the library's search: tinted
@property BOOL firstFound;                       // the first one found, also where no track is tinted since all were
@end

@interface TrackListView : NSView
@property (copy) void (^onPlay)(ListRow *);      // double-click or Return
@property (copy, nullable) void (^onLink)(LibraryFilter *);
@property (copy) void (^onClear)(void);          // Clear Upcoming
@property (nonatomic, copy) NSArray<ListRow *> *rows;
@property (readonly) NSView *keyView;            // takes the keyboard
- (void)selectFirstFound;                        // and scroll there
- (void)scrollToPlaying;
@property (nonatomic) BOOL playsOnClick;         // a single click plays, too
@property (readonly) CGFloat naturalHeight;      // enough for every row
@end

NS_ASSUME_NONNULL_END
