// Film posters from The Movie Database (themoviedb.org).  Only used if there is a token; sends nothing
// but a film's title and year.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface Posters : NSObject
/// `file` holds the "API Read Access Token" of a TMDB account; nil if there is no such file.
- (nullable instancetype)initWithTokenFile:(NSString *)file;
/// Any thread; waits for the network.  The poster (encoded) of the film that surely or most probably is meant, else nil.
/// answered: whether TMDB could be asked; if not, try again another time.  found: its year.
- (nullable NSData *)posterForTitle:(NSString *)title year:(nullable NSString *)year found:(NSString *_Nullable *_Nonnull)found answered:(BOOL *)answered;
/// Why nothing more is asked in this scan, nil if all is well.
@property (readonly, nullable) NSString *trouble;
@end

NS_ASSUME_NONNULL_END
