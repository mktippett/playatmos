// What a scan could not take into the library, and why: the list behind "16 problems". Only shows and reports clicks.

#import <Cocoa/Cocoa.h>
#import "Library.h"

NS_ASSUME_NONNULL_BEGIN

@interface ProblemList : NSViewController
- (instancetype)initWithProblems:(NSArray<LibraryProblem *> *)problems;
@property (copy, nullable) void (^onFinder)(NSString *path);
@end

NS_ASSUME_NONNULL_END
