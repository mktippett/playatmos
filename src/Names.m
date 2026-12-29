#import "Names.h"
#import "Library.h"

@implementation NameLink
- (instancetype)initWithRange:(NSRange)r of:(NSString *)tag keys:(NSSet<NSString *> *)keys {
    if (!(self = [super init])) return nil;
    _range = r; _name = [tag substringWithRange:r]; _keys = keys;
    return self;
}
@end

static NSArray<NSString *> *wordsOf(NSString *s) { return [[searchForm(s) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] componentsSeparatedByString:@" "]; }

// The words in alphabetical order, each once: the same for "Swedish Radio Choir, The" and "The Swedish Radio Choir",
// and for "Hemsing, Eldbjörg (Eldbjørg)" and "Eldbjørg Hemsing".
static NSString *keyOf(NSString *name) {
    NSMutableSet<NSString *> *w = [NSMutableSet setWithArray:wordsOf(name)];
    [w removeObject:@""];
    if (w.count > 1) [w removeObject:@"the"];
    return w.count ? [[w.allObjects sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@" "] : name.lowercaseString;   // "!!!"
}

// What lies between the matches of `separators` within `range`, without spaces around it.
static NSArray<NSValue *> *partsOf(NSString *s, NSRange range, NSRegularExpression *separators) {
    NSMutableArray<NSValue *> *r = [NSMutableArray array];
    NSCharacterSet *space = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    void (^add)(NSUInteger, NSUInteger) = ^(NSUInteger a, NSUInteger b) {
        while (a < b && [space characterIsMember:[s characterAtIndex:a]]) a++;
        while (b > a && [space characterIsMember:[s characterAtIndex:b - 1]]) b--;
        if (b > a) [r addObject:[NSValue valueWithRange:NSMakeRange(a, b - a)]];
    };
    NSUInteger from = range.location;
    for (NSTextCheckingResult *m in [separators matchesInString:s options:0 range:range]) { add(from, m.range.location); from = NSMaxRange(m.range); }
    add(from, NSMaxRange(range));
    return r;
}

// "conductor", "friends"
static BOOL isPlainWord(NSString *s) { return wordsOf(s).count == 1 && [s isEqualToString:s.lowercaseString] && ![s isEqualToString:s.uppercaseString]; }

@implementation NameIndex {
    NSRegularExpression *_strong, *_weak;                    // always between names, and also within them
    NSMutableSet<NSString *> *_whole;                        // names that stood alone in some tag
    NSMutableDictionary<NSString *, NSMutableIndexSet *> *_where;   // the tags a name is in
    NSMutableDictionary<NSString *, NSArray<NameLink *> *> *_names; // of each tag, one by one
}

- (instancetype)initWithTags:(NSArray<NSString *> *)tags {
    if (!(self = [super init])) return nil;
    _strong = [NSRegularExpression regularExpressionWithPattern:@";|\\s/\\s" options:0 error:nil];   // not "Trenkner/Speidel"
    _weak = [NSRegularExpression regularExpressionWithPattern:@",|\\s&\\s" options:0 error:nil];
    _whole = [NSMutableSet set]; _where = [NSMutableDictionary dictionary]; _names = [NSMutableDictionary dictionary];
    // "Brautigam, Ronald" is one name: two parts, one of them a single word. But not if that word is known as a name.
    NSMutableDictionary<NSString *, NSArray<NSString *> *> *turned = [NSMutableDictionary dictionary];
    for (NSString *t in [NSSet setWithArray:tags]) for (NSValue *v in partsOf(t, NSMakeRange(0, t.length), _strong)) {
        NSString *part = [t substringWithRange:v.rangeValue];
        NSArray<NSValue *> *p = partsOf(t, v.rangeValue, _weak);
        if (p.count == 1) [_whole addObject:keyOf(part)];
        if (p.count != 2 || [_weak numberOfMatchesInString:part options:0 range:NSMakeRange(0, part.length)] != 1 || ![part containsString:@","]) continue;
        NSString *a = [t substringWithRange:p[0].rangeValue], *b = [t substringWithRange:p[1].rangeValue];
        if (isPlainWord(b)) continue;   // "Gustavo Gimeno, conductor"
        if (wordsOf(a).count == 1 || wordsOf(b).count == 1) turned[keyOf(part)] = @[keyOf(a), keyOf(b)];
    }
    NSSet *alone = [_whole copy];
    [turned enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSArray<NSString *> *sides, BOOL *stop) {
        if (![alone containsObject:sides[0]] && ![alone containsObject:sides[1]]) [self->_whole addObject:key];
    }];
    for (NSUInteger i = 0; i < tags.count; i++) for (NameLink *n in [self namesIn:tags[i]]) for (NSString *k in n.keys) {
        if (!_where[k]) _where[k] = [NSMutableIndexSet indexSet];
        [_where[k] addIndex:i];
    }
    return self;
}

- (NSArray<NameLink *> *)namesIn:(NSString *)tag {
    if (_names[tag]) return _names[tag];
    NSMutableArray<NameLink *> *r = [NSMutableArray array];
    for (NSValue *v in partsOf(tag, NSMakeRange(0, tag.length), _strong)) {
        NSArray<NSValue *> *p = partsOf(tag, v.rangeValue, _weak);
        for (NSUInteger i = 0, n; i < p.count; i += n) {
            NSRange range = p[i].rangeValue;
            for (n = p.count - i; n > 1; n--) {   // the longest run that is known as one name
                NSRange run = NSUnionRange(range, p[i + n - 1].rangeValue);
                if ([_whole containsObject:keyOf([tag substringWithRange:run])]) { range = run; break; }
            }
            NSString *name = [tag substringWithRange:range], *key = keyOf(name);
            if ([key isEqualToString:@"artists various"] || [key isEqualToString:@"various"]) continue;
            if (i > 0 && isPlainWord(name) && ![_whole containsObject:key]) continue;   // else "deadmau5"
            [r addObject:[[NameLink alloc] initWithRange:range of:tag keys:[NSSet setWithObject:key]]];
        }
    }
    return _names[tag] = r;
}

- (NSArray<NameLink *> *)linksIn:(NSString *)tag {
    if (!tag.length) return @[];
    NSMutableArray<NameLink *> *r = [NSMutableArray array];
    NSCharacterSet *letters = NSCharacterSet.alphanumericCharacterSet;
    for (NameLink *n in [self namesIn:(NSString *_Nonnull)tag]) {
        NameLink *last = r.lastObject;
        NSUInteger end = NSMaxRange(last.range);
        BOOL joined = last && ![_strong firstMatchInString:(NSString *_Nonnull)tag options:0 range:NSMakeRange(end, n.range.location - end)]   // ";" leaves no doubt
            && [tag rangeOfCharacterFromSet:letters options:0 range:NSMakeRange(end, n.range.location - end)].location == NSNotFound   // next to each other
            && [_where[(NSString *_Nonnull)n.keys.anyObject] isEqual:_where[(NSString *_Nonnull)last.keys.anyObject]];
        if (joined) r[r.count - 1] = [[NameLink alloc] initWithRange:NSUnionRange(last.range, n.range) of:tag keys:[last.keys setByAddingObjectsFromSet:n.keys]];
        else [r addObject:n];
    }
    return r;
}

- (NSSet<NSString *> *)keysOf:(NSString *)name before:(NSSet<NSString *> *)keys {
    BOOL known = YES;
    for (NSString *k in keys) known &= _where[k] != nil;
    if (known) return keys;
    NSMutableSet *now = [NSMutableSet set];
    for (NameLink *n in [self namesIn:name]) [now unionSet:n.keys];
    return now.count ? now : keys;
}

- (BOOL)tag:(NSString *)tag hasAll:(NSSet<NSString *> *)keys {
    NSMutableSet *missing = [keys mutableCopy];
    for (NameLink *n in tag.length ? [self namesIn:(NSString *_Nonnull)tag] : @[]) [missing minusSet:n.keys];
    return !missing.count;
}
@end
