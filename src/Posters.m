#import "Posters.h"

@implementation Posters {
    NSString *_token, *_api, *_images;
    NSURLSession *_session;
    NSString *_trouble;
}
- (nullable instancetype)initWithTokenFile:(NSString *)file {
    if (!(self = [super init])) return nil;
    _token = [[NSString stringWithContentsOfFile:file encoding:NSUTF8StringEncoding error:nil] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!_token.length) return nil;
    NSString *test = NSProcessInfo.processInfo.environment[@"PLAYATMOS_TMDB"];   // a stand-in server for tests
    _api = test ?: @"https://api.themoviedb.org";
    _images = test ?: @"https://image.tmdb.org";
    NSURLSessionConfiguration *c = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    c.timeoutIntervalForRequest = 15;
    c.timeoutIntervalForResource = 40;
    c.HTTPAdditionalHeaders = @{ @"User-Agent": @"MovieLibrary/1.0" };
    _session = [NSURLSession sessionWithConfiguration:c];
    return self;
}
- (void)dealloc { [_session finishTasksAndInvalidate]; }
- (NSString *)trouble { @synchronized (self) { return _trouble; } }

- (nullable NSData *)get:(NSURL *)url token:(BOOL)token {
    if (!url || self.trouble) return nil;
    NSMutableURLRequest *q = [NSMutableURLRequest requestWithURL:url];
    if (token) [q setValue:[@"Bearer " stringByAppendingString:_token] forHTTPHeaderField:@"Authorization"];
    __block NSData *data; __block NSInteger status = 0;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [[_session dataTaskWithRequest:q completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        status = [r isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)r).statusCode : 0;
        if (!e) data = d;
        dispatch_semaphore_signal(done);
    }] resume];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    if (status == 200 && data) return data;
    if (status != 404) @synchronized (self) {   // the rest would fail too, each after a wait
        _trouble = status == 401 ? @"TMDB refused the token for posters" : status ? [NSString stringWithFormat:@"TMDB answered with error %ld", (long)status] : @"TMDB (posters) can't be reached";
    }
    return nil;
}

static NSString *plain(NSString *s) {   // for comparing titles
    s = [[s stringByReplacingOccurrencesOfString:@"&" withString:@"and"] stringByFoldingWithOptions:NSDiacriticInsensitiveSearch | NSCaseInsensitiveSearch locale:nil];
    return [[s componentsSeparatedByCharactersInSet:NSCharacterSet.alphanumericCharacterSet.invertedSet] componentsJoinedByString:@""];
}

// The title, then simpler or other forms of it that file names contain; from *parts on only parts of it.
static NSArray<NSString *> *formsOf(NSString *title, NSUInteger *parts) {
    NSMutableOrderedSet *r = [NSMutableOrderedSet orderedSetWithObject:title];
    NSString *(^without)(NSString *, NSString *) = ^(NSString *s, NSString *re) {
        return [[s stringByReplacingOccurrencesOfString:re withString:@"" options:NSRegularExpressionSearch | NSCaseInsensitiveSearch range:NSMakeRange(0, s.length)]
                stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@" ,-()"]];
    };
    NSString *t = without(title, @", Part [1-9]$");
    [r addObject:t];
    t = without(t, @"[ ,(-]+([0-9]+th anniversary|(the )?(director'?s|final|theatrical|extended|special|criterion)( (cut|edition|collection))|TC)\\b.*$");
    [r addObject:t];
    *parts = r.count;
    NSRange aka = [t rangeOfString:@" AKA " options:NSCaseInsensitiveSearch];
    if (aka.location != NSNotFound) { [r addObject:[t substringToIndex:aka.location]]; [r addObject:[t substringFromIndex:NSMaxRange(aka)]]; }
    NSRange paren = [t rangeOfString:@"("];
    if (paren.location != NSNotFound) { [r addObject:without([t substringToIndex:paren.location], @"^ +")]; [r addObject:without([t substringFromIndex:paren.location], @"^ +")]; }
    [r removeObject:@""];
    return r.array;
}

static NSString *str(NSDictionary *d, NSString *k) { return [d[k] isKindOfClass:NSString.class] ? d[k] : @""; }
static NSString *yearOf(NSDictionary *d) { NSString *s = str(d, @"release_date"); return s.length >= 4 ? [s substringToIndex:4] : @""; }

- (nullable NSArray<NSDictionary *> *)search:(NSString *)title year:(nullable NSString *)year {
    NSURLComponents *u = [NSURLComponents componentsWithString:[_api stringByAppendingString:@"/3/search/movie"]];
    NSMutableArray *q = [NSMutableArray arrayWithObject:[NSURLQueryItem queryItemWithName:@"query" value:title]];
    if (year) [q addObject:[NSURLQueryItem queryItemWithName:@"year" value:year]];
    u.queryItems = q;
    u.percentEncodedQuery = [u.percentEncodedQuery stringByReplacingOccurrencesOfString:@"+" withString:@"%2B"];
    NSData *d = [self get:u.URL token:YES];
    id j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    if (![j isKindOfClass:NSDictionary.class] || ![j[@"results"] isKindOfClass:NSArray.class]) return nil;
    NSMutableArray *r = [NSMutableArray array];
    for (id e in j[@"results"]) if ([e isKindOfClass:NSDictionary.class]) [r addObject:e];
    return r;
}

- (nullable NSData *)posterForTitle:(NSString *)title year:(nullable NSString *)year found:(NSString **)found answered:(BOOL *)answered {
    *answered = NO; *found = nil;
    NSDictionary *hit = nil;
    NSUInteger parts;
    NSArray<NSString *> *forms = formsOf(title, &parts);
    for (int pass = year ? 0 : 1; pass < 2 && !hit; pass++)
        for (NSUInteger i = 0; i < forms.count; i++) {
            NSString *form = forms[i];
            NSArray<NSDictionary *> *all = [self search:form year:pass == 0 ? year : nil];
            if (!all) return nil;
            NSMutableArray<NSDictionary *> *same = [NSMutableArray array];   // the same title
            for (NSDictionary *e in all) if ([plain(str(e, @"title")) isEqualToString:plain(form)] || [plain(str(e, @"original_title")) isEqualToString:plain(form)]) [same addObject:e];
            if (pass == 0) {
                for (NSDictionary *e in same) if (!hit && [yearOf(e) isEqualToString:year]) hit = e;
                if (!hit) hit = same.firstObject;
                // TMDB also knows titles in other languages, so another name can be right if the year is;
                // but for a part of the title that is too little.
                if (!hit && i < parts && all.count && abs(yearOf(all[0]).intValue - year.intValue) <= 1) hit = all[0];
            } else if (!year) hit = same.firstObject;       // the best known one
            else if (same.count == 1) hit = same[0];        // the file's year may be wrong
            if (hit) break;
        }
    if (!hit) { *answered = YES; return nil; }
    NSString *path = str(hit, @"poster_path");
    if (yearOf(hit).length) *found = yearOf(hit);
    if (!path.length) { *answered = YES; return nil; }
    NSData *d = [self get:[NSURL URLWithString:[_images stringByAppendingFormat:@"/t/p/w500%@", path]] token:NO];
    *answered = d != nil || !self.trouble;
    return d;
}
@end
