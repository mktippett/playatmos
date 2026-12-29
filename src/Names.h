// The names in artist tags such as "Ulf Wallin;Roland Pöntinen" or "Iceland Symphony Orchestra, Daníel Bjarnason":
// which parts are names of their own, going by all the tags of a library, and who is meant by them.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// One name, or several with "," or " & " between them that never occur without each other.
@interface NameLink : NSObject
@property (readonly) NSString *name;            // as the tag has it
@property (readonly) NSRange range;             // in the tag
@property (readonly) NSSet<NSString *> *keys;   // the same for "Brautigam, Ronald" and "Ronald Brautigam"
@end

@interface NameIndex : NSObject
/// The tag of each album, "" for none.
- (instancetype)initWithTags:(NSArray<NSString *> *)tags;
/// In the order of the tag, which should be one of those above. Not all text is a name: none for "Various Artists".
- (NSArray<NameLink *> *)linksIn:(nullable NSString *)tag;
/// Keys of a link made with an earlier index, whose tags may have been split otherwise.
- (NSSet<NSString *> *)keysOf:(NSString *)name before:(NSSet<NSString *> *)keys;
- (BOOL)tag:(nullable NSString *)tag hasAll:(NSSet<NSString *> *)keys;
@end

NS_ASSUME_NONNULL_END
