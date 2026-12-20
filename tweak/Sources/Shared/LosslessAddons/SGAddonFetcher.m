// Finds, downloads and hands over the files: see SGLosslessAddons.h. Everything here but the Wait for lossless pause
// runs on one serial queue (fetchQueue); the Lossless folder is only touched on Shared/Lossless's own store queue.
//
// Each song goes through the steps of BitChord's SourceResolver: the add-ons are asked one at a time in the listener's
// order, the first given kPatience before the next is asked alongside it, and the first good answer wins. Asking one
// is: search for the title and artist, keep only the rows that are this song (SGAddonMatcher), ask /stream for the
// best of them, refuse what isn't plain FLAC or ALAC, then read the first bytes: the address must answer, with FLAC
// or ALAC, and with a file big enough to be the whole song (lalith14's fork's fake-lossless check). Then, unlike
// BitChord, which streams it, the whole file is downloaded, checked again and put in the Lossless folder.
#import "SGLosslessAddons.h"
#import "SGAddonInternal.h"
#import "SGAddonClient.h"
#import "SGAddonMatcher.h"
#import "SGAddonTransfers.h"
#import "Core/SGCore.h"
#import "Core/SGDataRoot.h"
#import "Shared/Lossless/SGLossless.h"
#import "Shared/Lossless/SGLosslessStore.h"
#import "Shared/Player/PlayerState.h"
#import <AudioToolbox/AudioToolbox.h>

static const NSTimeInterval kPatience = 4;          // one add-on's turn before the next is asked alongside it
static const double kMaxDrift = 3;                  // seconds a copy's length may differ from Spotify's
static const double kStartWindow = 6;               // Wait for lossless pauses a song only this near its start
static const long long kLosslessFloorKbps = 300;    // below this on average, a "lossless" file is a padded preview
static const NSUInteger kStreamAttempts = 2;        // matched rows asked for a stream, per add-on
// How long a song is left alone after: no add-on had it; an add-on could not answer; the file was not what it said;
// its sound was another recording than Spotify's.
static const NSTimeInterval kMissRest = 6 * 3600, kFailRest = 2 * 60, kBadFileRest = 24 * 3600, kWrongSoundRest = 7 * 24 * 3600;

#pragma mark - small things

static dispatch_queue_t fetchQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("spotifyglass.lossless.addons", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    });
    return queue;
}

static void onQueue(dispatch_block_t block) {
    dispatch_async(fetchQueue(), block);
}

static NSString *megabytes(long long bytes) {
    if (bytes >= (1LL << 30)) return [NSString stringWithFormat:@"%.1f GB", bytes / 1073741824.0];
    return [NSString stringWithFormat:@"%.1f MB", bytes / 1048576.0];
}

static NSString *losslessFolder(void) {
    NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [documents stringByAppendingPathComponent:@"Lossless"];
}

static NSURL *supportFolder(void) {
    NSURL *root = SGDataRoot(NSApplicationSupportDirectory);
    return root ? [root URLByAppendingPathComponent:@"LosslessAddons" isDirectory:YES] : nil;
}

static NSURL *downloadsFolder(void) {
    NSURL *root = SGDataRoot(NSCachesDirectory) ?: [NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES];
    return [root URLByAppendingPathComponent:@"LosslessAddons" isDirectory:YES];
}

static NSString *quoted(NSString *title) {
    return [NSString stringWithFormat:@"'%@'", title];
}

@interface SGAddonConfig : NSObject
@property (nonatomic) BOOL wait;
@property (nonatomic) double waitSeconds;
@property (nonatomic) NSInteger ahead;
@property (nonatomic) BOOL cellular;
@property (nonatomic) long long cap;
@property (nonatomic, copy) NSArray<SGAddon *> *addons;   // the ones on, in order
@end
@implementation SGAddonConfig
@end

NSArray<NSNumber *> *SGLosslessAddonsCaps(void) {
    return @[@(500LL << 20), @(1LL << 30), @(2LL << 30), @(5LL << 30), @(10LL << 30)];
}

static SGAddonConfig *readConfig(void) {
    SGAddonConfig *config = [SGAddonConfig new];
    config.wait = SGInt(SGKeyLosslessAddonsStart, 0) == 1;
    config.waitSeconds = MAX(3, MIN(60, SGInt(SGKeyLosslessAddonsWait, 15)));
    config.ahead = MAX(0, MIN(3, SGInt(SGKeyLosslessAddonsAhead, 2)));
    config.cellular = !SGFlag(SGKeyLosslessAddonsWiFiOnly, NO);
    NSArray<NSNumber *> *caps = SGLosslessAddonsCaps();
    NSInteger cap = SGInt(SGKeyLosslessAddonsCap, 2);
    config.cap = caps[(NSUInteger)MAX(0, MIN((NSInteger)caps.count - 1, cap))].longLongValue;
    NSMutableArray *on = [NSMutableArray array];
    for (SGAddon *addon in SGAddonsLoad()) if (addon.enabled) [on addObject:addon];
    config.addons = on;
    return config;
}

#pragma mark - what is kept (fetchQueue)

// files: Lossless folder file name -> {uri, title, artist, addon, bytes, format, added, used}
// rejected: track URI -> {until, why, title}
static NSMutableDictionary *sg_state;

static NSMutableDictionary *state(void) {
    if (sg_state) return sg_state;
    NSURL *file = [supportFolder() URLByAppendingPathComponent:@"state.plist"];
    NSDictionary *read = file ? [NSDictionary dictionaryWithContentsOfURL:file] : nil;
    sg_state = [NSMutableDictionary dictionary];
    for (NSString *part in @[@"files", @"rejected"]) {
        NSDictionary *entries = [read[part] isKindOfClass:NSDictionary.class] ? read[part] : @{};
        NSMutableDictionary *copy = [NSMutableDictionary dictionary];
        [entries enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
            if ([key isKindOfClass:NSString.class] && [value isKindOfClass:NSDictionary.class]) copy[key] = [value mutableCopy];
        }];
        sg_state[part] = copy;
    }
    return sg_state;
}

static NSMutableDictionary<NSString *, NSMutableDictionary *> *files(void) { return state()[@"files"]; }
static NSMutableDictionary<NSString *, NSMutableDictionary *> *rejected(void) { return state()[@"rejected"]; }

static void saveState(void) {
    NSURL *folder = supportFolder();
    if (!folder) return;
    [NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:NULL];
    NSError *error = nil;
    if (![state() writeToURL:[folder URLByAppendingPathComponent:@"state.plist"] error:&error])
        SGLog(@"lossless add-ons: state not kept: %@", error.localizedDescription);
}

// The rejection standing for `uri`, nil once it has run out.
static NSDictionary *rejection(NSString *uri) {
    NSDictionary *entry = rejected()[uri];
    NSDate *until = entry[@"until"];
    if (entry && (![until isKindOfClass:NSDate.class] || until.timeIntervalSinceNow <= 0)) {
        [rejected() removeObjectForKey:uri];
        saveState();
        return nil;
    }
    return entry;
}

static void reject(NSString *uri, NSString *title, NSTimeInterval rest, NSString *why) {
    rejected()[uri] = [@{@"until": [NSDate dateWithTimeIntervalSinceNow:rest], @"why": why ?: @"", @"title": title ?: @""} mutableCopy];
    // Bounded: the oldest go first.
    if (rejected().count > 500) {
        NSArray *keys = [rejected() keysSortedByValueUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [a[@"until"] compare:b[@"until"]];
        }];
        [rejected() removeObjectsForKeys:[keys subarrayWithRange:NSMakeRange(0, keys.count - 500)]];
    }
    saveState();
}

// Deletes a file the add-ons gave, on the store queue.
static void deleteFile(NSString *name) {
    [files() removeObjectForKey:name];
    dispatch_queue_t store = SGLosslessStoreQueue();
    NSString *path = [losslessFolder() stringByAppendingPathComponent:name];
    dispatch_block_t remove = ^{ [NSFileManager.defaultManager removeItemAtPath:path error:NULL]; };
    if (store) dispatch_async(store, remove);
    else remove();
}

// Over the storage limit, the files played least recently go, never one of `keep`.
static void enforceCap(long long cap, NSSet<NSString *> *keep) {
    NSFileManager *manager = NSFileManager.defaultManager;
    long long total = 0;
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (NSString *name in files().allKeys) {
        if (![manager fileExistsAtPath:[losslessFolder() stringByAppendingPathComponent:name]]) {
            [files() removeObjectForKey:name];
            continue;
        }
        total += [files()[name][@"bytes"] longLongValue];
        [names addObject:name];
    }
    [names sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        NSDate *ua = files()[a][@"used"], *ub = files()[b][@"used"];
        return [ua isKindOfClass:NSDate.class] && [ub isKindOfClass:NSDate.class] ? [ua compare:ub] : NSOrderedSame;
    }];
    for (NSString *name in names) {
        if (total <= cap) break;
        NSDictionary *entry = files()[name];
        if ([keep containsObject:entry[@"uri"]]) continue;
        long long bytes = [entry[@"bytes"] longLongValue];
        SGAddonLog(@"storage limit %@: deleted %@ (%@), the least recently played", megabytes(cap), quoted(entry[@"title"] ?: name), megabytes(bytes));
        deleteFile(name);
        total -= bytes;
    }
    saveState();
}

static NSString *ownFileFor(NSString *path) {
    NSString *name = path.lastPathComponent;
    return name && files()[name] ? name : nil;
}

#pragma mark - jobs

@class SGAddonResolve;

@interface SGAddonFound : NSObject
@property (nonatomic, strong) SGAddon *addon;
@property (nonatomic, strong) NSURL *url;
@property (nonatomic, copy) NSString *kind;   // flac or m4a
@property (nonatomic) long long total;
@end
@implementation SGAddonFound
@end

@interface SGAddonJob : NSObject
@property (nonatomic, copy) NSString *uri, *title, *artist;
@property (nonatomic) double duration;
@property (nonatomic) BOOL current, cancelled;
@property (nonatomic) double started;
@property (nonatomic, strong) SGAddonConfig *config;
@property (nonatomic, strong) SGAddonResolve *resolve;
@property (nonatomic, strong) NSURLSessionTask *task;
@property (nonatomic, readonly) NSString *named;
@end
@implementation SGAddonJob
- (NSString *)named { return quoted(self.title); }
@end

static NSMutableDictionary<NSString *, SGAddonJob *> *sg_jobs;   // by track URI
static NSMutableArray<NSDictionary *> *sg_ahead;                 // songs up next waiting their turn
static void startNextAhead(void);
static void jobEnded(SGAddonJob *job, BOOL saved);

static NSMutableDictionary<NSString *, SGAddonJob *> *jobs(void) {
    if (!sg_jobs) sg_jobs = [NSMutableDictionary dictionary];
    return sg_jobs;
}

// What the first bytes say the file is: flac, m4a (ALAC or not, read again once downloaded), or nil.
static NSString *sniff(NSData *head) {
    const uint8_t *bytes = head.bytes;
    NSUInteger length = head.length;
    if (length >= 4 && memcmp(bytes, "fLaC", 4) == 0) return @"flac";
    if (length >= 8 && memcmp(bytes + 4, "ftyp", 4) == 0) return @"m4a";
    if (length >= 3 && memcmp(bytes, "ID3", 3) == 0) {
        NSData *marker = [@"fLaC" dataUsingEncoding:NSASCIIStringEncoding];
        if ([head rangeOfData:marker options:0 range:NSMakeRange(0, length)].location != NSNotFound) return @"flac";
    }
    return nil;
}

static BOOL textHas(NSString *text, NSArray<NSString *> *words) {
    NSString *lower = text.lowercaseString;
    for (NSString *word in words) if ([lower containsString:word]) return YES;
    return NO;
}

static NSString *joined(NSDictionary *row, NSArray<NSString *> *keys) {
    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *key in keys) {
        id value = row[key];
        if ([value isKindOfClass:NSArray.class]) value = [value componentsJoinedByString:@" "];
        NSString *text = [value isKindOfClass:NSString.class] ? value : [value isKindOfClass:NSNumber.class] ? [value stringValue] : nil;
        if (text.length) [parts addObject:text];
    }
    return [parts componentsJoinedByString:@" "];
}

static BOOL rowIsAtmos(NSDictionary *row) {
    if ([row[@"atmos"] isEqual:@YES]) return YES;
    return textHas(joined(row, @[@"audioQuality", @"audioMode", @"audioModes", @"format"]), @[@"atmos", @"dolby", @"eac3", @"ec-3", @"ec3"]);
}

static BOOL rowSaysLossless(NSDictionary *row) {
    return textHas(joined(row, @[@"format", @"audioQuality", @"quality"]), @[@"flac", @"alac", @"lossless", @"hi_res", @"hires", @"hi-res", @"master"]);
}

// Why a /stream answer can't be a file for the Lossless folder, or nil.
static NSString *streamRefusal(NSDictionary *stream) {
    id encrypted = stream[@"encrypted"];
    BOOL locked = [encrypted isKindOfClass:NSNumber.class] ? [encrypted boolValue]
        : [encrypted isKindOfClass:NSString.class] && [encrypted length] && ![@[@"false", @"none", @"0"] containsObject:[encrypted lowercaseString]];
    if (locked) return @"it is encrypted";
    NSString *transport = joined(stream, @[@"manifest", @"mediaType", @"format", @"mimeType"]).lowercaseString;
    NSString *path = [NSURL URLWithString:SGAddonRowText(stream, @"url")].path.lowercaseString ?: @"";
    if (textHas(transport, @[@"dash", @"mpd", @"hls", @"m3u8", @"mpegurl"]) || [path hasSuffix:@".mpd"] || [path hasSuffix:@".m3u8"])
        return @"it is a streaming playlist (DASH or HLS), not a file";
    NSString *codec = joined(stream, @[@"codec", @"fileCodec", @"container", @"containerFormat", @"audioMode", @"audioModes"]).lowercaseString;
    if (textHas(codec, @[@"atmos", @"eac3", @"ec-3", @"ec3"])) return @"it is a Dolby Atmos mix";
    NSString *said = [NSString stringWithFormat:@"%@ %@", codec, joined(stream, @[@"format", @"quality", @"streamQuality", @"audioQuality"])].lowercaseString;
    BOOL lossless = textHas(said, @[@"flac", @"alac", @"lossless", @"hi_res", @"hires", @"hi-res", @"wav"]);
    if (!lossless && textHas(said, @[@"mp3", @"aac", @"opus", @"ogg", @"vorbis", @"320", @"256", @"128", @"kbps"]))
        return [NSString stringWithFormat:@"it is lossy (%@)", [said stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]];
    return nil;
}

#pragma mark - asking one add-on

@interface SGAddonAsk : NSObject
@property (nonatomic, strong) SGAddonJob *job;
@property (nonatomic, strong) SGAddon *addon;
@property (nonatomic, strong) SGAddonClient *client;
@property (nonatomic, copy) NSArray<NSString *> *queries;
@property (nonatomic) NSUInteger queryIndex, candidateIndex;
@property (nonatomic, copy) NSArray<NSDictionary *> *candidates;
@property (nonatomic) BOOL sawFailure, stopped;
@property (nonatomic, copy) NSString *why;
@property (nonatomic) double started;
@property (nonatomic, copy) void (^done)(SGAddonFound *found, SGAddonAnswer answer, NSString *why);
@end

@implementation SGAddonAsk

- (BOOL)over {
    return self.stopped || self.job.cancelled;
}

- (void)start {
    self.client = [SGAddonClient clientFor:self.addon];
    self.client.cellular = self.job.config.cellular;
    self.queries = SGAddonQueries(self.job.title, self.job.artist);
    self.started = CFAbsoluteTimeGetCurrent();
    [self nextQuery];
}

- (void)finish:(SGAddonFound *)found answer:(SGAddonAnswer)answer why:(NSString *)why {
    void (^done)(SGAddonFound *, SGAddonAnswer, NSString *) = self.done;
    self.done = nil;
    if (done) done(found, answer, why);
}

- (void)endWithoutFile {
    [self finish:nil answer:self.sawFailure ? SGAddonAnswerFailed : SGAddonAnswerMiss why:self.why ?: @"no match"];
}

- (void)nextQuery {
    if ([self over]) { [self finish:nil answer:SGAddonAnswerFailed why:@"stopped"]; return; }
    if (self.queryIndex >= self.queries.count) { [self endWithoutFile]; return; }
    NSString *query = self.queries[self.queryIndex++];
    SGAddonJob *job = self.job;
    [self.client search:query title:job.title artist:job.artist done:^(NSArray<NSDictionary *> *rows, SGAddonAnswer answer, NSString *why) {
        onQueue(^{ [self searched:query rows:rows answer:answer why:why]; });
    }];
}

- (void)searched:(NSString *)query rows:(NSArray<NSDictionary *> *)rows answer:(SGAddonAnswer)answer why:(NSString *)why {
    if ([self over]) { [self finish:nil answer:SGAddonAnswerFailed why:@"stopped"]; return; }
    SGAddonJob *job = self.job;
    if (answer == SGAddonAnswerFailed) {
        // A search the add-on could not answer costs it its turn.
        self.sawFailure = YES;
        self.why = why;
        [self endWithoutFile]; return;
    }
    NSMutableArray<NSDictionary *> *matched = [NSMutableArray array], *others = [NSMutableArray array];
    for (NSDictionary *row in SGAddonRanked(rows, job.title, job.artist, job.duration, kMaxDrift)) {
        if (rowIsAtmos(row)) continue;
        [(rowSaysLossless(row) ? matched : others) addObject:row];
    }
    [matched addObjectsFromArray:others];
    if (!matched.count) {
        SGAddonLog(@"%@: %lu result(s) for \"%@\", none is %@ by %@%@", self.addon.name, (unsigned long)rows.count, query,
                   job.named, job.artist, job.duration > 0 ? [NSString stringWithFormat:@" (%@)", SGAddonClock(job.duration)] : @"");
        self.why = @"no match";
        [self nextQuery]; return;
    }
    NSDictionary *best = matched.firstObject;
    double length = SGAddonRowDuration(best);
    SGAddonLog(@"%@ matched '%@' by %@%@ for %@", self.addon.name, SGAddonRowText(best, @"title"), SGAddonRowText(best, @"artist"),
               length > 0 ? [NSString stringWithFormat:@" (%@)", SGAddonClock(length)] : @"", job.named);
    self.candidates = [matched subarrayWithRange:NSMakeRange(0, MIN(kStreamAttempts, matched.count))];
    self.candidateIndex = 0;
    [self nextCandidate];
}

- (void)nextCandidate {
    if ([self over]) { [self finish:nil answer:SGAddonAnswerFailed why:@"stopped"]; return; }
    // The rows matched answer for this add-on: another search would find the same.
    if (self.candidateIndex >= self.candidates.count) { [self endWithoutFile]; return; }
    NSDictionary *row = self.candidates[self.candidateIndex++];
    NSString *trackId = SGAddonRowText(row, @"id");
    [self.client stream:trackId done:^(NSDictionary *stream, SGAddonAnswer answer, NSString *why) {
        onQueue(^{ [self streamed:stream row:row answer:answer why:why]; });
    }];
}

- (void)streamed:(NSDictionary *)stream row:(NSDictionary *)row answer:(SGAddonAnswer)answer why:(NSString *)why {
    if ([self over]) { [self finish:nil answer:SGAddonAnswerFailed why:@"stopped"]; return; }
    if (answer != SGAddonAnswerFound) {
        if (answer == SGAddonAnswerFailed) self.sawFailure = YES;
        self.why = why;
        // The search row's own address is the fallback when /stream has nothing.
        NSString *own = SGAddonRowText(row, @"streamURL");
        if (own.length) {
            SGAddonLog(@"%@: no stream for %@ (%@); using the search row's own address", self.addon.name, self.job.named, why);
            NSMutableDictionary *fallback = [NSMutableDictionary dictionaryWithObject:own forKey:@"url"];
            if (SGAddonRowText(row, @"format").length) fallback[@"format"] = SGAddonRowText(row, @"format");
            [self check:fallback]; return;
        }
        SGAddonLog(@"%@: no stream for %@ (%@)", self.addon.name, self.job.named, why);
        [self nextCandidate]; return;
    }
    [self check:stream];
}

- (void)check:(NSDictionary *)stream {
    NSString *refusal = streamRefusal(stream);
    NSURL *url = [NSURL URLWithString:SGAddonRowText(stream, @"url")];
    NSString *scheme = url.scheme.lowercaseString;
    if (!refusal && !([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"])) refusal = @"its address can't be downloaded";
    if (refusal) {
        SGAddonLog(@"%@: passing over its copy of %@: %@", self.addon.name, self.job.named, refusal);
        self.why = refusal;
        [self nextCandidate]; return;
    }
    double asked = CFAbsoluteTimeGetCurrent();
    [SGAddonTransfers.shared probe:url cellular:self.job.config.cellular done:^(NSHTTPURLResponse *response, NSData *head, NSError *error) {
        onQueue(^{ [self probed:url response:response head:head error:error asked:asked]; });
    }];
}

- (void)probed:(NSURL *)url response:(NSHTTPURLResponse *)response head:(NSData *)head error:(NSError *)error asked:(double)asked {
    if ([self over]) { [self finish:nil answer:SGAddonAnswerFailed why:@"stopped"]; return; }
    SGAddonJob *job = self.job;
    NSString *host = url.host ?: @"?";
    if (!response) {
        SGAddonLog(@"%@'s copy of %@ sent no audio (%@); passing over it", self.addon.name, job.named, error.localizedDescription ?: @"no answer");
        self.why = @"sent no audio";
        [self nextCandidate]; return;
    }
    NSString *kind = sniff(head);
    if (!kind) {
        NSString *start = head.length >= 4 ? [[NSString alloc] initWithData:[head subdataWithRange:NSMakeRange(0, 4)] encoding:NSASCIIStringEncoding] : nil;
        SGAddonLog(@"%@'s copy of %@ isn't FLAC or ALAC (it starts \"%@\"); passing over it", self.addon.name, job.named, start ?: @"?");
        self.why = @"not FLAC or ALAC";
        [self nextCandidate]; return;
    }
    long long total = SGAddonTotalLength(response);
    if (total > 0 && job.duration >= 60) {
        long long kbps = total * 8 / (long long)job.duration / 1000;
        if (kbps < kLosslessFloorKbps) {
            SGAddonLog(@"Fake-lossless check: skipped a %@ copy from %@, %@ for %@ (%lld kbps) is too small to be the whole song; "
                       @"most likely a 30 s preview padded with silence", kind.uppercaseString, host, megabytes(total), SGAddonClock(job.duration), kbps);
            self.why = @"a padded preview";
            [self nextCandidate]; return;
        }
    }
    SGAddonLog(@"%@'s copy of %@ sent its first bytes at %ld ms: %@%@", self.addon.name, job.named, SGAddonMs(asked), kind.uppercaseString,
               total > 0 ? [NSString stringWithFormat:@", %@%@", megabytes(total),
                            job.duration > 0 ? [NSString stringWithFormat:@" (%lld kbps on average)", total * 8 / (long long)job.duration / 1000] : @""] : @"");
    SGAddonFound *found = [SGAddonFound new];
    found.addon = self.addon;
    found.url = url;
    found.kind = kind;
    found.total = total;
    [self finish:found answer:SGAddonAnswerFound why:nil];
}

@end

#pragma mark - the add-ons in turn

@interface SGAddonResolve : NSObject
@property (nonatomic, strong) SGAddonJob *job;
@property (nonatomic, copy) void (^done)(SGAddonFound *found, BOOL anyFailed);
@end

@implementation SGAddonResolve {
    NSUInteger _next;
    NSMutableDictionary<NSNumber *, SGAddonAsk *> *_running;
    NSMutableSet<NSString *> *_hadNothing;   // hosts of add-ons that answered they don't have it
    BOOL _anyFailed, _finished;
}

- (void)start {
    _running = [NSMutableDictionary dictionary];
    _hadNothing = [NSMutableSet set];
    if (![self askNext]) [self end:nil];
}

- (void)end:(SGAddonFound *)found {
    if (_finished) return;
    _finished = YES;
    for (SGAddonAsk *ask in _running.allValues) {
        ask.stopped = YES;
        ask.done = nil;
    }
    [_running removeAllObjects];
    void (^done)(SGAddonFound *, BOOL) = self.done;
    self.done = nil;
    if (done) done(found, _anyFailed);
}

// Starts the next add-on worth asking; NO when none is left.
- (BOOL)askNext {
    NSArray<SGAddon *> *addons = self.job.config.addons;
    SGAddonJob *job = self.job;
    while (_next < addons.count) {
        NSUInteger index = _next++;
        SGAddon *addon = addons[index];
        if ([_hadNothing containsObject:addon.host]) {
            SGAddonLog(@"%@ (backup) not asked for %@: an earlier copy of the same add-on doesn't have it", addon.name, job.named);
            continue;
        }
        NSDate *resting = [SGAddonClient clientFor:addon].restingUntil;
        if (resting) {
            SGAddonLog(@"%@ is resting after too many requests until %@; skipped for %@", addon.name, SGAddonTimeOfDay(resting), job.named);
            _anyFailed = YES;
            continue;
        }
        SGAddonLog(@"asking %@ for %@ (%lu of %lu, one at a time)", addon.name, job.named, (unsigned long)index + 1, (unsigned long)addons.count);
        SGAddonAsk *ask = [SGAddonAsk new];
        ask.job = job;
        ask.addon = addon;
        __weak typeof(self) weakSelf = self;
        ask.done = ^(SGAddonFound *found, SGAddonAnswer answer, NSString *why) {
            [weakSelf answered:index found:found answer:answer why:why];
        };
        _running[@(index)] = ask;
        [ask start];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kPatience * NSEC_PER_SEC)), fetchQueue(), ^{
            [weakSelf patienceOver:index];
        });
        return YES;
    }
    return NO;
}

- (void)patienceOver:(NSUInteger)index {
    if (_finished || self.job.cancelled || !_running[@(index)] || _next >= self.job.config.addons.count) return;
    SGAddonLog(@"%@ hasn't answered %@ in %.0f s; asking the next add-on alongside it", _running[@(index)].addon.name, self.job.named, kPatience);
    [self askNext];
}

- (void)answered:(NSUInteger)index found:(SGAddonFound *)found answer:(SGAddonAnswer)answer why:(NSString *)why {
    SGAddonAsk *ask = _running[@(index)];
    if (_finished || !ask) return;
    [_running removeObjectForKey:@(index)];
    SGAddonJob *job = self.job;
    if (found) {
        NSUInteger unasked = job.config.addons.count - _next;
        SGAddonLog(@"%@ has %@%@%@", ask.addon.name, job.named,
                   _running.count ? [NSString stringWithFormat:@"; stopped the %lu still looking", (unsigned long)_running.count] : @"",
                   unasked ? [NSString stringWithFormat:@"; the %lu after it weren't asked", (unsigned long)unasked] : @"");
        [self end:found]; return;
    }
    if (answer == SGAddonAnswerFailed) {
        _anyFailed = YES;
        NSDate *resting = ask.client.restingUntil;
        SGAddonLog(@"%@ couldn't answer for %@ (%@) in %ld ms%@", ask.addon.name, job.named, why ?: @"no answer", SGAddonMs(ask.started),
                   resting ? [NSString stringWithFormat:@"; resting it until %@", SGAddonTimeOfDay(resting)] : @"");
    } else {
        [_hadNothing addObject:ask.addon.host];
        SGAddonLog(@"%@ doesn't have %@ (%@) in %ld ms", ask.addon.name, job.named, why ?: @"no match", SGAddonMs(ask.started));
    }
    if (![self askNext] && !_running.count) {
        SGAddonLog(@"no add-on left to ask for %@", job.named);
        [self end:nil];
    }
}

@end

#pragma mark - downloading and handing over

static NSString *safeName(NSString *text) {
    NSMutableCharacterSet *bad = [NSMutableCharacterSet characterSetWithCharactersInString:@"/\\:?%*|\"<>"];
    [bad formUnionWithCharacterSet:NSCharacterSet.controlCharacterSet];
    NSString *clean = [[text componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@"-"];
    clean = [clean stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@" .-"]];
    if (clean.length > 60) clean = [clean substringToIndex:[clean rangeOfComposedCharacterSequenceAtIndex:60].location];
    return clean.length ? clean : @"Song";
}

static NSString *fileNameFor(SGAddonJob *job, NSString *kind) {
    uint32_t hash = 2166136261u;
    for (NSUInteger i = 0; i < job.uri.length; i++) hash = (hash ^ [job.uri characterAtIndex:i]) * 16777619u;
    return [NSString stringWithFormat:@"%@ - %@ [addon %08x].%@", safeName(job.artist), safeName(job.title), hash, kind];
}

// Why the downloaded file can't go in the folder, or nil; *summary describes it ("FLAC · 44.1 kHz · 16-bit").
static NSString *verify(NSURL *file, SGAddonJob *job, NSString *kind, long long *bytes, NSString **summary) {
    NSNumber *size = nil;
    [file getResourceValue:&size forKey:NSURLFileSizeKey error:NULL];
    *bytes = size.longLongValue;
    if (*bytes < 64 * 1024) return [NSString stringWithFormat:@"it is only %lld KB", *bytes / 1024];
    if (job.duration >= 60 && *bytes * 8 / (long long)job.duration / 1000 < kLosslessFloorKbps)
        return [NSString stringWithFormat:@"%@ for %@ is too small to be the whole song (a padded preview)", megabytes(*bytes), SGAddonClock(job.duration)];
    AudioFileID audio = NULL;
    AudioFileTypeID hint = [kind isEqualToString:@"flac"] ? kAudioFileFLACType : kAudioFileM4AType;
    OSStatus status = AudioFileOpenURL((__bridge CFURLRef)file, kAudioFileReadPermission, hint, &audio);
    if (status != noErr || !audio) return [NSString stringWithFormat:@"it doesn't open as audio (%d)", (int)status];
    AudioStreamBasicDescription format = {0};
    UInt32 formatSize = sizeof format;
    Float64 seconds = 0;
    UInt32 secondsSize = sizeof seconds;
    OSStatus formatStatus = AudioFileGetProperty(audio, kAudioFilePropertyDataFormat, &formatSize, &format);
    AudioFileGetProperty(audio, kAudioFilePropertyEstimatedDuration, &secondsSize, &seconds);
    AudioFileClose(audio);
    if (formatStatus != noErr) return @"its format can't be read";
    if (format.mFormatID != kAudioFormatFLAC && format.mFormatID != kAudioFormatAppleLossless) {
        UInt32 id4 = CFSwapInt32HostToBig(format.mFormatID);
        NSString *name = [[NSString alloc] initWithBytes:&id4 length:4 encoding:NSASCIIStringEncoding];
        return [NSString stringWithFormat:@"it is lossy ('%@' audio)", name ?: @"?"];
    }
    if (job.duration > 0 && seconds > 0 && fabs(seconds - job.duration) > kMaxDrift)
        return [NSString stringWithFormat:@"it is %@ long and the song is %@", SGAddonClock(seconds), SGAddonClock(job.duration)];
    NSArray *depths = @[@"", @"16-bit", @"20-bit", @"24-bit", @"32-bit"];
    UInt32 flag = format.mFormatFlags & 0x7;
    NSString *depth = flag < depths.count ? depths[flag] : @"";
    *summary = [NSString stringWithFormat:@"%@ · %g kHz%@", format.mFormatID == kAudioFormatFLAC ? @"FLAC" : @"ALAC",
                format.mSampleRate / 1000.0, [depth length] ? [@" · " stringByAppendingString:depth] : @""];
    return nil;
}

static void handOver(SGAddonJob *job, SGAddonFound *found, NSURL *temporary, long long bytes, NSString *summary) {
    dispatch_queue_t store = SGLosslessStoreQueue();
    if (!store) {
        [NSFileManager.defaultManager removeItemAtURL:temporary error:NULL];
        SGAddonLog(@"%@ downloaded, but Lossless files is off until Spotify restarts", job.named);
        jobEnded(job, NO); return;
    }
    NSString *name = fileNameFor(job, found.kind);
    dispatch_async(store, ^{
        NSString *destination = [SGLosslessStoreDirectory() stringByAppendingPathComponent:name];
        NSFileManager *manager = NSFileManager.defaultManager;
        [manager removeItemAtPath:destination error:NULL];
        NSError *error = nil;
        BOOL moved = [manager moveItemAtURL:temporary toURL:[NSURL fileURLWithPath:destination] error:&error];
        BOOL remembered = moved && SGLosslessStoreRemember(job.uri, destination);
        if (moved && !remembered) [manager removeItemAtPath:destination error:NULL];
        if (!moved) [manager removeItemAtURL:temporary error:NULL];
        onQueue(^{
            if (!remembered) {
                SGAddonLog(@"%@ couldn't go in the Lossless folder: %@", job.named, error.localizedDescription ?: @"its index refused it");
                reject(job.uri, job.title, kFailRest, @"the Lossless folder refused it");
                jobEnded(job, NO); return;
            }
            NSDate *now = NSDate.date;
            files()[name] = [@{@"uri": job.uri, @"title": job.title ?: @"", @"artist": job.artist ?: @"", @"addon": found.addon.name ?: @"",
                               @"bytes": @(bytes), @"format": summary ?: found.kind, @"added": now, @"used": now} mutableCopy];
            saveState();
            SGAddonLog(@"saved %@ from %@: %@, %@ in %.1f s%@", job.named, found.addon.name, summary ?: found.kind.uppercaseString,
                       megabytes(bytes), CFAbsoluteTimeGetCurrent() - job.started,
                       job.current ? @"; it takes over from Spotify's sound once lined up, about 4 s of playing" : @"; ready for when it plays");
            jobEnded(job, YES);
        });
    });
}

static void download(SGAddonJob *job, SGAddonFound *found) {
    NSURL *temporary = [downloadsFolder() URLByAppendingPathComponent:[NSString stringWithFormat:@"%@.%@", NSUUID.UUID.UUIDString, found.kind]];
    SGAddonLog(@"downloading %@ from %@%@", job.named, found.addon.name, found.total > 0 ? [NSString stringWithFormat:@": %@", megabytes(found.total)] : @"");
    double started = CFAbsoluteTimeGetCurrent();
    job.task = [SGAddonTransfers.shared download:found.url to:temporary cellular:job.config.cellular done:^(NSHTTPURLResponse *response, NSError *error) {
        onQueue(^{
            job.task = nil;
            if (job.cancelled) {
                [NSFileManager.defaultManager removeItemAtURL:temporary error:NULL];
                return;
            }
            if (!response) {
                SGAddonLog(@"download of %@ from %@ failed after %.1f s: %@", job.named, found.addon.name,
                           CFAbsoluteTimeGetCurrent() - started, error.localizedDescription ?: @"no answer");
                reject(job.uri, job.title, kFailRest, @"the download failed");
                jobEnded(job, NO); return;
            }
            long long bytes = 0;
            NSString *summary = nil;
            NSString *refusal = verify(temporary, job, found.kind, &bytes, &summary);
            if (refusal) {
                [NSFileManager.defaultManager removeItemAtURL:temporary error:NULL];
                SGAddonLog(@"%@'s file for %@ isn't kept: %@", found.addon.name, job.named, refusal);
                reject(job.uri, job.title, kBadFileRest, refusal);
                jobEnded(job, NO); return;
            }
            handOver(job, found, temporary, bytes, summary);
        });
    }];
}

static void startJob(NSDictionary *entry, SGAddonConfig *config) {
    SGAddonJob *job = [SGAddonJob new];
    job.uri = entry[@"uri"];
    job.title = entry[@"title"];
    job.artist = entry[@"artist"];
    job.duration = [entry[@"duration"] doubleValue];
    job.current = [entry[@"current"] boolValue];
    job.config = config;
    job.started = CFAbsoluteTimeGetCurrent();
    jobs()[job.uri] = job;
    SGAddonLog(@"%@ by %@%@: no lossless file yet; asking your add-ons (%@)", job.named, job.artist.length ? job.artist : @"?",
               job.duration > 0 ? [NSString stringWithFormat:@" (%@)", SGAddonClock(job.duration)] : @"", job.current ? @"now playing" : @"up next");
    SGAddonResolve *resolve = [SGAddonResolve new];
    resolve.job = job;
    __weak SGAddonJob *weakJob = job;
    resolve.done = ^(SGAddonFound *found, BOOL anyFailed) {
        SGAddonJob *current = weakJob;
        if (!current || current.cancelled) return;
        current.resolve = nil;
        if (found) { download(current, found); return; }
        SGAddonLog(@"no add-on has %@ %@; Spotify's own sound stays", current.named,
                   anyFailed ? @"right now (some couldn't answer; asking again in a few minutes)" : @"(asking again in 6 hours)");
        reject(current.uri, current.title, anyFailed ? kFailRest : kMissRest, anyFailed ? @"add-ons couldn't answer" : @"no add-on has it");
        jobEnded(current, NO);
    };
    job.resolve = resolve;
    [resolve start];
}

#pragma mark - Wait for lossless (main thread)

static NSString *sg_waitURI, *sg_waitTitle;
static NSTimer *sg_waitTimer;
static double sg_waitStarted;
static NSMutableSet<NSString *> *sg_waited;   // songs already waited for once this launch

static void endWait(BOOL resume, NSString *why) {
    if (!sg_waitURI) return;
    [sg_waitTimer invalidate];
    sg_waitTimer = nil;
    NSString *uri = sg_waitURI, *title = sg_waitTitle;
    sg_waitURI = nil;
    sg_waitTitle = nil;
    id player = SGPlayerInstance();
    SPTPlayerState *state = SGPlayerState();
    BOOL same = [SGURIString(state.track.URI) isEqualToString:uri];
    if (resume && same && state.isPaused && [player respondsToSelector:@selector(resume:)]) {
        [(id<SPTPlayer>)player resume:nil];
        SGAddonLog(@"Wait for lossless: playing %@ after %.1f s: %@", quoted(title), CFAbsoluteTimeGetCurrent() - sg_waitStarted, why);
    } else {
        SGAddonLog(@"Wait for lossless: stopped waiting for %@ (%@)", quoted(title), same ? why : @"the song changed");
    }
}

static void beginWait(NSString *uri, NSString *title, SGAddonConfig *config) {
    if (!config.wait || sg_waitURI || [sg_waited containsObject:uri]) return;
    SPTPlayerState *state = SGPlayerState();
    if (![SGURIString(state.track.URI) isEqualToString:uri] || !state.isPlaying || state.isPaused || state.position > kStartWindow) return;
    id player = SGPlayerInstance();
    if (![player respondsToSelector:@selector(pause:)]) return;
    if (!sg_waited) sg_waited = [NSMutableSet set];
    if (sg_waited.count > 500) [sg_waited removeAllObjects];
    [sg_waited addObject:uri];
    sg_waitURI = uri;
    sg_waitTitle = title;
    sg_waitStarted = CFAbsoluteTimeGetCurrent();
    [(id<SPTPlayer>)player pause:nil];
    SGAddonLog(@"Wait for lossless: paused %@ until its FLAC is ready (up to %.0f s)", quoted(title), config.waitSeconds);
    sg_waitTimer = [NSTimer scheduledTimerWithTimeInterval:config.waitSeconds repeats:NO block:^(NSTimer *timer) {
        if (sg_waitTimer != timer) return;
        endWait(YES, [NSString stringWithFormat:@"no file after %.0f s, so Spotify's sound", config.waitSeconds]);
    }];
}

#pragma mark - the queue of songs

static void jobEnded(SGAddonJob *job, BOOL saved) {
    if (jobs()[job.uri] == job) [jobs() removeObjectForKey:job.uri];
    job.resolve = nil;
    NSString *uri = job.uri;
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([sg_waitURI isEqualToString:uri]) endWait(YES, saved ? @"its file is ready" : @"no file, so Spotify's sound");
    });
    if (saved) {
        NSMutableSet *keep = [NSMutableSet setWithArray:jobs().allKeys];
        [keep addObject:uri];
        for (NSDictionary *entry in sg_ahead) [keep addObject:entry[@"uri"]];
        enforceCap(job.config.cap, keep);
    }
    startNextAhead();
}

static void startNextAhead(void) {
    for (SGAddonJob *job in jobs().allValues) if (!job.current) return;   // one song ahead at a time
    while (sg_ahead.count) {
        NSDictionary *entry = sg_ahead.firstObject;
        [sg_ahead removeObjectAtIndex:0];
        if (jobs()[entry[@"uri"]] || rejection(entry[@"uri"])) continue;
        startJob(entry, entry[@"config"]);
        return;
    }
}

static void cancelJob(SGAddonJob *job) {
    job.cancelled = YES;
    [job.task cancel];
    job.task = nil;
    job.resolve = nil;
    if (jobs()[job.uri] == job) [jobs() removeObjectForKey:job.uri];
}

static void stopEverything(NSString *why) {
    for (SGAddonJob *job in jobs().allValues) {
        cancelJob(job);
        SGAddonLog(@"stopped looking for %@: %@", job.named, why);
    }
    [jobs() removeAllObjects];
    [sg_ahead removeAllObjects];
}

// `missing`: the songs without a file, now playing first. `present`: the file of the song playing, if any.
static void want(NSArray<NSDictionary *> *missing, NSString *present, NSString *currentURI, NSString *currentTitle, SGAddonConfig *config) {
    if (present) {
        NSString *name = ownFileFor(present);
        if (name) {
            files()[name][@"used"] = NSDate.date;
            saveState();
        }
    }
    NSMutableSet<NSString *> *wanted = [NSMutableSet set];
    for (NSDictionary *entry in missing) [wanted addObject:entry[@"uri"]];
    for (SGAddonJob *job in jobs().allValues) {
        if ([wanted containsObject:job.uri]) continue;
        cancelJob(job);
        SGAddonLog(@"stopped looking for %@: it's no longer playing or up next", job.named);
    }
    if (!sg_ahead) sg_ahead = [NSMutableArray array];
    [sg_ahead removeAllObjects];
    static NSMutableSet<NSString *> *told;
    if (!told || told.count > 1000) told = [NSMutableSet set];
    for (NSDictionary *entry in missing) {
        NSString *uri = entry[@"uri"];
        BOOL current = [entry[@"current"] boolValue];
        NSDictionary *no = rejection(uri);
        if (no) {
            NSString *key = [NSString stringWithFormat:@"%@|%@", uri, no[@"until"]];
            if (current && ![told containsObject:key]) {
                [told addObject:key];
                SGAddonLog(@"%@: not asking yet (%@); asking again after %@", quoted(entry[@"title"]), no[@"why"], SGAddonTimeOfDay(no[@"until"]));
            }
            continue;
        }
        SGAddonJob *job = jobs()[uri];
        if (job) {
            job.current = current;
            continue;
        }
        if (current) startJob(entry, config);
        else {
            NSMutableDictionary *queued = [entry mutableCopy];
            queued[@"config"] = config;
            [sg_ahead addObject:queued];
        }
    }
    startNextAhead();
    if (currentURI && jobs()[currentURI]) {
        dispatch_async(dispatch_get_main_queue(), ^{ beginWait(currentURI, currentTitle, config); });
    }
}

#pragma mark - entry points

static NSDictionary *wantFor(SPTPlayerTrack *track, double duration, BOOL current) {
    NSString *uri = SGURIString(track.URI);
    if (![uri hasPrefix:@"spotify:track:"]) return nil;
    NSString *title = [track.trackTitle isKindOfClass:NSString.class] ? track.trackTitle : nil;
    if (!title.length) return nil;
    NSString *artist = [track respondsToSelector:@selector(artistName)] && [track.artistName isKindOfClass:NSString.class] ? track.artistName : @"";
    if (duration <= 0 && [track respondsToSelector:@selector(metadata)]) {
        NSDictionary *metadata = [track.metadata isKindOfClass:NSDictionary.class] ? track.metadata : nil;
        id length = metadata[@"duration"];
        if ([length respondsToSelector:@selector(doubleValue)] && [length doubleValue] > 0) duration = [length doubleValue] / 1000;
    }
    return @{@"uri": uri, @"title": title, @"artist": artist, @"duration": @(MAX(0, duration)), @"current": @(current)};
}

void SGLosslessAddonsReconcile(SPTPlayerState *state) {
    NSString *uri = SGURIString(state.track.URI);
    if (sg_waitURI && ![sg_waitURI isEqualToString:uri]) endWait(NO, @"the song changed");
    dispatch_queue_t store = SGLosslessStoreQueue();
    SGAddonConfig *config = SGFlag(SGKeyLosslessAddons, NO) && store && state && !SGPlayerPlaybackIsRemote() ? readConfig() : nil;
    if (!config.addons.count) {
        endWait(YES, @"add-ons are off");
        onQueue(^{ if (jobs().count) stopEverything(@"add-ons are off or playback moved to another device"); });
        return;
    }
    NSMutableArray<NSDictionary *> *wants = [NSMutableArray array];
    NSDictionary *current = wantFor(state.track, state.duration, YES);
    if (current) [wants addObject:current];
    if (config.ahead > 0) {
        for (SPTPlayerTrack *track in SGPlayerUpcomingTracks(state, (NSUInteger)config.ahead)) {
            NSDictionary *next = wantFor(track, 0, NO);
            if (next && ![next[@"uri"] isEqualToString:current[@"uri"]]) [wants addObject:next];
        }
    }
    NSString *currentURI = current[@"uri"], *currentTitle = current[@"title"];
    dispatch_async(store, ^{
        NSMutableArray<NSDictionary *> *missing = [NSMutableArray array];
        NSString *present = nil;
        for (NSDictionary *entry in wants) {
            NSString *path = nil;
            if ([entry[@"current"] boolValue]) {
                path = SGLosslessStoreFile(entry[@"uri"], entry[@"title"], [entry[@"duration"] doubleValue]);
                present = path;
                if (!path) [missing addObject:entry];
            } else if (!SGLosslessStoreHas(entry[@"uri"], entry[@"title"])) {
                [missing addObject:entry];
            }
        }
        onQueue(^{ want(missing, present, currentURI, currentTitle, config); });
    });
}

void SGLosslessAddonsFileFailed(NSString *uri, NSString *path) {
    if (!uri || !path) return;
    onQueue(^{
        NSString *name = ownFileFor(path);
        if (!name) return;
        NSDictionary *entry = files()[name];
        SGAddonLog(@"%@'s file for %@ doesn't sound like what Spotify plays (another recording or master); deleted it, "
                   @"and not asking for this song again for a week", entry[@"addon"], quoted(entry[@"title"]));
        deleteFile(name);
        reject(uri, entry[@"title"], kWrongSoundRest, @"its file didn't sound like Spotify's");
    });
}

void SGLosslessAddonsPlaying(NSString *uri, NSString *path, double fileSeconds) {
    if (!path) return;
    onQueue(^{
        NSString *name = ownFileFor(path);
        if (!name) return;
        NSMutableDictionary *entry = files()[name];
        entry[@"used"] = NSDate.date;
        saveState();
        SGAddonLog(@"lossless playing %@ from %@'s file (%@) from %.1f s", quoted(entry[@"title"]), entry[@"addon"], entry[@"format"], fileSeconds);
    });
}

void SGAddonsUsage(void (^done)(NSUInteger count, long long bytes)) {
    onQueue(^{
        NSFileManager *manager = NSFileManager.defaultManager;
        NSUInteger count = 0;
        long long bytes = 0;
        for (NSString *name in files().allKeys) {
            if (![manager fileExistsAtPath:[losslessFolder() stringByAppendingPathComponent:name]]) continue;
            count++;
            bytes += [files()[name][@"bytes"] longLongValue];
        }
        dispatch_async(dispatch_get_main_queue(), ^{ done(count, bytes); });
    });
}

void SGAddonsDeleteSaved(void (^done)(NSUInteger count)) {
    onQueue(^{
        NSArray *names = files().allKeys;
        for (NSString *name in names) {
            NSDictionary *entry = files()[name];
            deleteFile(name);
            // Not straight back: the song playing or up next would otherwise download again at once.
            if ([entry[@"uri"] isKindOfClass:NSString.class]) reject(entry[@"uri"], entry[@"title"], 3600, @"you deleted its file");
        }
        saveState();
        SGAddonLog(@"deleted the %lu saved song(s)", (unsigned long)names.count);
        dispatch_async(dispatch_get_main_queue(), ^{ done(names.count); });
    });
}

void SGAddonsListChanged(void) {
    onQueue(^{
        // A new or re-enabled add-on may have what the others didn't.
        [rejected() removeAllObjects];
        saveState();
    });
}
