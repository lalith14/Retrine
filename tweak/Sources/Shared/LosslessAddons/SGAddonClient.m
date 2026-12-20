// Ported from BitChord's AddonClient.swift (GPL-3.0), with lalith14's fork's handling of HTTP 429.
#import "SGAddonClient.h"
#import "SGAddonMatcher.h"

// How long a manifest is trusted: a new settings schema is picked up within one sitting.
static const NSTimeInterval kManifestTTL = 10 * 60;
// An add-on that answered 429 is left alone for this long, longer when its Retry-After asks, never longer than the cap.
// A rate limit is not waited out and asked again while a song waits: that only keeps the limit going.
static const NSTimeInterval kRest = 3 * 60, kRestCap = 15 * 60;
// A ceiling on the whole call: a server dribbling a byte at a time never trips an idle timeout. The protocol asks
// add-ons to answer a search in under 5 s and a stream in under 3.
static const NSTimeInterval kIdleTimeout = 15, kCallTimeout = 20;

static NSString *const kBitChordAuth = @"needs BitChord app verification, which only BitChord's own app can do";

@implementation SGAddonClient {
    NSLock *_lock;
    NSDate *_quietUntil;
    NSDictionary *_manifest;
    NSDate *_manifestAt;
}

+ (NSURLSession *)session {
    static NSURLSession *session;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        config.timeoutIntervalForRequest = kIdleTimeout;
        config.HTTPMaximumConnectionsPerHost = 4;
        config.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        session = [NSURLSession sessionWithConfiguration:config];
    });
    return session;
}

+ (instancetype)clientFor:(SGAddon *)addon {
    static NSMutableDictionary<NSString *, SGAddonClient *> *clients;
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        clients = [NSMutableDictionary dictionary];
        lock = [NSLock new];
    });
    NSString *key = [NSString stringWithFormat:@"%@|%@", addon.identifier, addon.url];
    [lock lock];
    SGAddonClient *client = clients[key];
    if (!client) {
        client = [[SGAddonClient alloc] initWithAddon:addon];
        clients[key] = client;
    }
    [lock unlock];
    return client;
}

- (instancetype)initWithAddon:(SGAddon *)addon {
    if (!(self = [super init])) return nil;
    _addon = addon;
    _lock = [NSLock new];
    _cellular = YES;
    return self;
}

- (NSDate *)restingUntil {
    [_lock lock];
    NSDate *until = _quietUntil;
    [_lock unlock];
    return until && until.timeIntervalSinceNow > 0 ? until : nil;
}

#pragma mark - addresses

static NSString *encoded(NSString *text, NSCharacterSet *allowed) {
    return [text stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: @"";
}

static NSCharacterSet *unreserved(void) {
    return [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~"];
}

// {base}/{segments…}?{params}, every part encoded: an id holding / or ? can't rewrite the request into another
// endpoint.
- (NSURL *)endpoint:(NSArray<NSString *> *)segments params:(NSArray<NSArray<NSString *> *> *)params {
    NSURLComponents *components = [NSURLComponents componentsWithString:_addon.url];
    NSString *scheme = components.scheme.lowercaseString;
    if (!components || !([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"]) || !components.host.length) return nil;
    NSString *path = components.percentEncodedPath ?: @"";
    while ([path hasSuffix:@"/"]) path = [path substringToIndex:path.length - 1];
    NSMutableCharacterSet *segment = [unreserved() mutableCopy];
    [segment addCharactersInString:@"!$&'()*+,;=:@"];
    for (NSString *part in segments) path = [path stringByAppendingFormat:@"/%@", encoded(part, segment)];
    components.percentEncodedPath = path;
    NSMutableArray<NSString *> *query = [NSMutableArray array];
    if (components.percentEncodedQuery.length) [query addObject:components.percentEncodedQuery];
    for (NSArray<NSString *> *pair in params) {
        [query addObject:[NSString stringWithFormat:@"%@=%@", encoded(pair[0], unreserved()), encoded(pair[1], unreserved())]];
    }
    components.percentEncodedQuery = query.count ? [query componentsJoinedByString:@"&"] : nil;
    return components.URL;
}

// The endpoint part of a request to this add-on (/search, /stream/<id>), never the token-bearing base.
- (NSString *)describe:(NSURL *)url {
    NSString *full = url.absoluteString;
    NSRange query = [full rangeOfString:@"?"];
    if (query.location != NSNotFound) full = [full substringToIndex:query.location];
    NSString *endpoint = [full hasPrefix:_addon.url] ? [full substringFromIndex:_addon.url.length] : @"";
    return [SGAddonRedact(_addon.url) stringByAppendingString:endpoint];
}

#pragma mark - transport

// One GET, the add-on's own back-pressure honoured: while it rests every call fails at once, without a request.
- (void)get:(NSURL *)url done:(void (^)(id json, SGAddonAnswer answer, NSString *why))done {
    NSDate *resting = self.restingUntil;
    if (resting) {
        done(nil, SGAddonAnswerFailed, [NSString stringWithFormat:@"resting after a rate limit until %@", SGAddonTimeOfDay(resting)]);
        return;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    request.allowsCellularAccess = self.cellular;
    double started = CFAbsoluteTimeGetCurrent();
    NSString *call = [self describe:url];
    __block BOOL finished = NO;
    NSLock *once = [NSLock new];
    BOOL (^claim)(void) = ^BOOL {
        [once lock];
        BOOL first = !finished;
        finished = YES;
        [once unlock];
        return first;
    };
    __weak typeof(self) weakSelf = self;
    NSURLSessionDataTask *task = [SGAddonClient.session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (!claim()) return;
        SGAddonClient *me = weakSelf;
        NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)response : nil;
        NSInteger status = http.statusCode;
        if (error || !http) {
            NSString *why = error.localizedDescription ?: @"no answer";
            SGAddonLog(@"  ✗ %@ failed after %ld ms: %@", call, SGAddonMs(started), why);
            done(nil, SGAddonAnswerFailed, why);
            return;
        }
        if (status == 404) {
            done(nil, SGAddonAnswerMiss, @"HTTP 404");
            return;
        }
        if (status == 429) {
            NSString *header = [http valueForHTTPHeaderField:@"Retry-After"];
            double stated = [[header stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] doubleValue];
            NSDate *until = [NSDate dateWithTimeIntervalSinceNow:MIN(MAX(isfinite(stated) ? stated : 0, kRest), kRestCap)];
            if (me) {
                [me->_lock lock];
                me->_quietUntil = until;
                [me->_lock unlock];
            }
            SGAddonLog(@"  ✗ %@ said too many requests (Retry-After: %@); resting it until %@, so songs don't wait on it",
                       call, header ?: @"none", SGAddonTimeOfDay(until));
            done(nil, SGAddonAnswerFailed, @"rate limiting Retrine");
            return;
        }
        if (status < 200 || status >= 300) {
            NSString *why = [NSString stringWithFormat:@"HTTP %ld", (long)status];
            NSString *challenge = [[http valueForHTTPHeaderField:@"WWW-Authenticate"] lowercaseString];
            if (status == 401 && [challenge hasPrefix:@"bitchord"]) why = kBitChordAuth;
            SGAddonLog(@"  ✗ %@ failed after %ld ms: %@", call, SGAddonMs(started), why);
            done(nil, SGAddonAnswerFailed, why);
            return;
        }
        id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        if (!json) {
            SGAddonLog(@"  ✗ %@ answered something other than JSON", call);
            done(nil, SGAddonAnswerFailed, @"an answer that isn't JSON");
            return;
        }
        SGAddonLog(@"  ✓ %@ answered in %ld ms", call, SGAddonMs(started));
        done(json, SGAddonAnswerFound, nil);
    }];
    [task resume];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kCallTimeout * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if (!claim()) return;
        [task cancel];
        SGAddonLog(@"  ✗ %@ gave up after %.0f s", call, kCallTimeout);
        done(nil, SGAddonAnswerFailed, @"timed out");
    });
}

#pragma mark - manifest and settings

- (void)manifest:(void (^)(NSDictionary *manifest, NSString *error))done {
    [_lock lock];
    NSDictionary *kept = _manifestAt && -_manifestAt.timeIntervalSinceNow < kManifestTTL ? _manifest : nil;
    [_lock unlock];
    if (kept) {
        done(kept, nil);
        return;
    }
    NSURL *url = [NSURL URLWithString:[_addon.url stringByAppendingString:@"/manifest.json"]];
    if (!url) {
        done(nil, @"not a usable address");
        return;
    }
    __weak typeof(self) weakSelf = self;
    [self get:url done:^(id json, SGAddonAnswer answer, NSString *why) {
        if (answer == SGAddonAnswerMiss) {
            done(nil, @"no manifest at that address");
            return;
        }
        if (answer != SGAddonAnswerFound) {
            done(nil, why);
            return;
        }
        NSDictionary *manifest = [json isKindOfClass:NSDictionary.class] ? json : nil;
        id identifier = manifest[@"id"];
        if (![identifier isKindOfClass:NSString.class] || ![identifier length]) {
            done(nil, @"that address answered, but not with an add-on manifest");
            return;
        }
        // Only search is required, and only when the add-on said what it does at all.
        NSArray *resources = [manifest[@"resources"] isKindOfClass:NSArray.class] ? manifest[@"resources"] : @[];
        BOOL searches = !resources.count;
        for (id resource in resources) {
            if ([resource isKindOfClass:NSString.class] && [resource caseInsensitiveCompare:@"search"] == NSOrderedSame) searches = YES;
        }
        if (!searches) {
            done(nil, @"this add-on can't search, which Retrine needs");
            return;
        }
        SGAddonClient *me = weakSelf;
        if (me) {
            [me->_lock lock];
            me->_manifest = manifest;
            me->_manifestAt = NSDate.date;
            [me->_lock unlock];
        }
        done(manifest, nil);
    }];
}

static NSString *queryValue(id value) {
    if ([value isKindOfClass:NSString.class]) return value;
    if ([value isKindOfClass:NSNumber.class]) {
        if (CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) return [value boolValue] ? @"true" : @"false";
        return [value stringValue];
    }
    return nil;
}

static BOOL containsAny(NSString *text, NSArray<NSString *> *words) {
    for (NSString *word in words) if ([text containsString:word]) return YES;
    return NO;
}

// The option of an add-on's `quality` setting that best answers a request for lossless: Hi-Res above plain CD
// lossless whatever the order, then anything lossless, then high, then the first.
static NSString *losslessOption(NSArray *options) {
    NSString *best = nil, *high = nil, *first = nil;
    NSInteger bestScore = 0;
    for (id option in options) {
        NSString *value, *label;
        if ([option isKindOfClass:NSDictionary.class]) {
            value = queryValue(option[@"value"]);
            label = queryValue(option[@"label"]) ?: queryValue(option[@"name"]);
        } else {
            value = queryValue(option);
        }
        if (!value.length) continue;
        if (!first) first = value;
        NSString *text = [[NSString stringWithFormat:@"%@ %@", value, label ?: @""] lowercaseString];
        NSArray *lossy = @[@"mp3", @"aac", @"opus", @"ogg", @"320", @"256", @"128", @"96", @"64", @"low", @"normal", @"standard"];
        NSInteger score = 0;
        if (containsAny(text, @[@"hi-res", @"hires", @"hi_res", @"24-bit", @"24bit", @"24 bit"]) && !containsAny(text, @[@"mp3", @"aac", @"opus", @"ogg"])) score = 100;
        else if (containsAny(text, @[@"master", @"studio", @"max", @"ultra"]) && !containsAny(text, lossy)) score = 90;
        else if ([value caseInsensitiveCompare:@"LOSSLESS"] == NSOrderedSame) score = 20;
        else if (containsAny(text, @[@"lossless", @"flac", @"alac", @"hifi", @"wav", @"16-bit", @"16bit", @"best"])) score = 10;
        if (score > bestScore) { bestScore = score; best = value; }
        if (!high && containsAny(text, @[@"high", @"320", @"normal", @"standard"])) high = value;
    }
    return best ?: high ?: first;
}

// What travels with every search and stream: the add-on's declared defaults (what the reference host sends when the
// listener changed nothing), then `quality` set to lossless in the add-on's own words.
- (void)params:(void (^)(NSMutableArray<NSArray<NSString *> *> *params))done {
    [self manifest:^(NSDictionary *manifest, NSString *error) {
        NSMutableArray<NSArray<NSString *> *> *params = [NSMutableArray array];
        NSArray *quality = nil;
        NSArray *settings = [manifest[@"settings"] isKindOfClass:NSArray.class] ? manifest[@"settings"] : @[];
        for (id setting in settings) {
            if (![setting isKindOfClass:NSDictionary.class]) continue;
            NSString *key = queryValue(setting[@"key"]);
            if (!key.length) continue;
            if ([key isEqualToString:@"quality"]) quality = [setting[@"options"] isKindOfClass:NSArray.class] ? setting[@"options"] : @[];
            NSString *value = queryValue(setting[@"default"]);
            if (value) [params addObject:@[key, value]];
        }
        NSString *lossless = (quality.count ? losslessOption(quality) : nil) ?: @"LOSSLESS";
        NSIndexSet *old = [params indexesOfObjectsPassingTest:^BOOL(NSArray *pair, NSUInteger index, BOOL *stop) {
            return [pair[0] isEqualToString:@"quality"];
        }];
        [params removeObjectsAtIndexes:old];
        [params addObject:@[@"quality", lossless]];
        done(params);
    }];
}

#pragma mark - search and stream

- (void)search:(NSString *)query title:(NSString *)title artist:(NSString *)artist
          done:(void (^)(NSArray<NSDictionary *> *rows, SGAddonAnswer answer, NSString *why))done {
    __weak typeof(self) weakSelf = self;
    [self params:^(NSMutableArray<NSArray<NSString *> *> *params) {
        SGAddonClient *me = weakSelf;
        if (!me) return;
        if (title.length) [params addObject:@[@"title", title]];
        if (artist.length) [params addObject:@[@"artist", artist]];
        [params addObject:@[@"q", query]];
        NSURL *url = [me endpoint:@[@"search"] params:params];
        if (!url) {
            done(@[], SGAddonAnswerFailed, @"not a usable address");
            return;
        }
        [me get:url done:^(id json, SGAddonAnswer answer, NSString *why) {
            if (answer != SGAddonAnswerFound) {
                done(@[], answer, why);
                return;
            }
            NSArray *tracks = [json isKindOfClass:NSDictionary.class] && [json[@"tracks"] isKindOfClass:NSArray.class] ? json[@"tracks"] : @[];
            NSMutableArray<NSDictionary *> *rows = [NSMutableArray array];
            for (id row in tracks) {
                if (![row isKindOfClass:NSDictionary.class]) continue;
                if (!SGAddonRowText(row, @"id").length || !SGAddonRowText(row, @"title").length) continue;
                [rows addObject:row];
            }
            done(rows, rows.count ? SGAddonAnswerFound : SGAddonAnswerMiss, rows.count ? nil : @"no results");
        }];
    }];
}

- (void)stream:(NSString *)trackId done:(void (^)(NSDictionary *stream, SGAddonAnswer answer, NSString *why))done {
    __weak typeof(self) weakSelf = self;
    [self params:^(NSMutableArray<NSArray<NSString *> *> *params) {
        SGAddonClient *me = weakSelf;
        if (!me) return;
        NSURL *url = [me endpoint:@[@"stream", trackId] params:params];
        if (!url) {
            done(nil, SGAddonAnswerFailed, @"not a usable address");
            return;
        }
        [me get:url done:^(id json, SGAddonAnswer answer, NSString *why) {
            if (answer != SGAddonAnswerFound) {
                done(nil, answer, why);
                return;
            }
            NSDictionary *stream = [json isKindOfClass:NSDictionary.class] ? json : nil;
            if (!SGAddonRowText(stream, @"url").length) {
                // It answered and has nothing for this one: in its own words when it gave any.
                NSString *reason = SGAddonRowText(stream, @"error");
                done(nil, SGAddonAnswerMiss, reason.length ? reason : @"no stream address");
                return;
            }
            done(stream, SGAddonAnswerFound, nil);
        }];
    }];
}

@end
