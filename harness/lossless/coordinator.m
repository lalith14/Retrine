#import "../harness-fail.h"
#import <AVFoundation/AVFoundation.h>
#import <mach/mach_time.h>
#import <stdlib.h>
#import "Core/SGCore.h"
#import "Shared/Player/PlayerState.h"
#import "Shared/Player/SpeedPitch.h"
#import "Shared/Sing/Sing.h"
#import "Shared/SpotifyPrefs/SpotifyPrefs.h"
#import "SGLossless.h"
#import "SGLosslessStore.h"

@interface SPTPlayerTrack ()
@property (nonatomic, readwrite, strong) id URI;
@property (nonatomic, readwrite, strong) NSString *trackTitle;
@end
@implementation SPTPlayerTrack
@end
@interface SPTPlayerOptions ()
@property (nonatomic, readwrite) BOOL repeatingTrack;
@end
@implementation SPTPlayerOptions
@end
@interface SPTPlayerState ()
@property (nonatomic, readwrite, strong) SPTPlayerTrack *track;
@property (nonatomic, readwrite, strong) SPTPlayerOptions *options;
@property (nonatomic, readwrite, strong) NSArray *future;
@property (nonatomic, readwrite) double position, duration, playbackSpeed;
@property (nonatomic, readwrite) BOOL isPaused, isPlaying;
@end
@implementation SPTPlayerState
@end
@interface SPTEsperantoPlayer : NSObject
- (id)seekTo:(double)position relative:(long long)relative options:(id)options creatorTimestampPositionMs:(double)creator;
- (id)skipToNextTrackWithOptions:(id)options track:(id)track loggingParams:(id)params;
- (id)skipToPreviousTrackWithOptions:(id)options track:(id)track loggingParams:(id)params;
- (id)stop;
@end
@implementation SPTEsperantoPlayer
- (id)seekTo:(double)position relative:(long long)relative options:(id)options creatorTimestampPositionMs:(double)creator { return nil; }
- (id)skipToNextTrackWithOptions:(id)options track:(id)track loggingParams:(id)params { return nil; }
- (id)skipToPreviousTrackWithOptions:(id)options track:(id)track loggingParams:(id)params { return nil; }
- (id)stop { return nil; }
@end

static BOOL loaded, sing, sourceSilent, anchorOK, watchArmed = YES, storeWritable = YES;
static SGPlayerSourceState sourceState = SGPlayerSourceStateUnknown;
static uint64_t sourceLife = 1;
static BOOL sourceSawSilence = NO;
static BOOL autoDeliverAudio = YES;
static BOOL observingSource;
static uint64_t waitingLifetime;
static BOOL (^waitCallback)(uint64_t);
static NSUInteger observeArmCount, reconcileTimerFires, retryTimerFires;
static NSInteger cell = 3, wifi = 5;
static NSUInteger writes, remembered, admissions, playingLogs;
static double audioPosition = NAN, lastAnchorHint = NAN;
static NSMutableArray<NSNumber *> *anchorHints;
static SPTPlayerState *state;
static id<SGPlayerStateObserver> observer, sourceEventsObserver;
static SPTPreferences *preferences;
static NSString *file, *indexed, *title = @"Match";
static uint64_t serial, currentToken, reservedEpoch, epoch = 1, revision;
static dispatch_block_t storeChanged, onReserveBeforeEpoch, onReserveAfterEpoch;
static void schedule(dispatch_queue_t q, dispatch_block_t b);

@implementation _TtC31Preferences_CorePreferencesImpl28SPTPreferencesImplementation
- (NSInteger)playbackSpeed { return loaded ? 100 : 0; }
- (NSInteger)audioPlayBitrate { return cell; }
- (NSInteger)audioPlayBitrateNonMetered { return wifi; }
- (void)setAudioPlayBitrate:(NSInteger)x { cell = x; ++writes; }
- (void)setAudioPlayBitrateNonMetered:(NSInteger)x { wifi = x; ++writes; }
@end
SPTPreferences *SGSpotifyPreferences(void) { return preferences.playbackSpeed ? preferences : nil; }
@interface WithoutBitrate : NSObject
- (NSInteger)playbackSpeed;
@end
@implementation WithoutBitrate
- (NSInteger)playbackSpeed { return 100; }
@end
BOOL SGHidden(NSString *key) {
    if (getenv("LOSSLESS_OFF")) return NO;
    return [key isEqual:SGKeyLossless];
}
BOOL SGSingOn(void) { return sing; }
double SGSingSourcePosition(SPTPlayerState *s) { return s.position; }
NSNotificationName const SGSingChangedNotification = @"sing";
NSString *SGURIString(id uri) { return uri; }
void SGAddPlayerStateObserver(id<SGPlayerStateObserver> o) { observer = o; }
SPTPlayerState *SGPlayerState(void) { return state; }
NSNotificationName const SGPlayerSpeedDidChangeNotification = @"speed";
NSNotificationName const SGLosslessWriterFailed = @"failure";
NSNotificationName const SGLosslessSourceDidChange = @"source";
uint64_t SGPlayerSourceEpoch(void) { return epoch; }
static uint64_t sourceTokenLife(void) {
    return (sourceLife << 1) | (sourceSawSilence ? 1ULL : 0ULL);
}
static void maybeResetClassification(void) {
    if (!observingSource && !reservedEpoch) {
        sourceState = SGPlayerSourceStateUnknown;
        sourceSawSilence = NO;
        ++sourceLife;
    }
}
SGPlayerSourceState SGPlayerSourceStatus(uint64_t *lifetime) {
    if (lifetime) *lifetime = sourceTokenLife();
    return sourceState;
}
BOOL SGPlayerSourceSilent(void) { return sourceState == SGPlayerSourceStateSilent; }
SGPlayerSourceState SGLosslessObserveSource(uint64_t *lifetime, BOOL (^onFirstSounding)(uint64_t)) {
    observingSource = YES;
    uint64_t tok = sourceTokenLife();
    if (lifetime) *lifetime = tok;
    waitingLifetime = tok;
    if (sourceState == SGPlayerSourceStateUnknown) {
        ++observeArmCount;
        waitCallback = [onFirstSounding copy];
    } else {
        waitCallback = nil;
    }
    return sourceState;
}
void SGLosslessStopObservingSource(void) {
    observingSource = NO;
    waitingLifetime = 0;
    waitCallback = nil;
    maybeResetClassification();
}
void SGPlayerInvalidateSource(void) {
    ++epoch;
    if (reservedEpoch && reservedEpoch != epoch) {
        currentToken = 0;
        reservedEpoch = 0;
        maybeResetClassification();
    }
}
void SGLosslessSourceChanged(void) {
    if (reservedEpoch && reservedEpoch != epoch) {
        currentToken = 0;
        reservedEpoch = 0;
        maybeResetClassification();
    }
}
uint64_t SGLosslessReserve(uint64_t *e) {
    if (onReserveBeforeEpoch) { dispatch_block_t b = onReserveBeforeEpoch; onReserveBeforeEpoch = nil; b(); }
    observingSource = NO;
    waitCallback = nil;
    waitingLifetime = 0;
    *e = reservedEpoch = epoch; ++admissions; uint64_t tok = currentToken = ++serial;
    if (onReserveAfterEpoch) { dispatch_block_t b = onReserveAfterEpoch; onReserveAfterEpoch = nil; b(); }
    return tok;
}
BOOL SGLosslessCurrent(uint64_t t, uint64_t e) { return currentToken == t && epoch == e; }
void SGLosslessCancel(uint64_t t, BOOL release) {
    if (currentToken == t) {
        currentToken = 0;
        reservedEpoch = 0;
        maybeResetClassification();
    }
}
NSDictionary *SGLosslessAnchorReserved(uint64_t t, uint64_t e, NSString *path, double hint, NSString **error) {
    lastAnchorHint = hint;
    [anchorHints addObject:@(hint)];
    double playing = isfinite(audioPosition) ? audioPosition : state.position;
    BOOL inWindow = hint < 0 || (playing >= MAX(0.0, hint - 8.0) && playing <= hint + 8.0);
    if (anchorOK && inWindow && SGLosslessCurrent(t, e)) return @{@"file_seconds": @(playing)};
    *error = @"no match"; return nil;
}
BOOL SGLosslessStoreObserve(dispatch_queue_t q, dispatch_block_t b) { storeChanged = [b copy]; return watchArmed; }
uint64_t SGLosslessStoreRevision(void) { return revision; }
NSString *SGLosslessStoreFile(NSString *uri, NSString *name, double duration) {
    HARNESS_CHECK(storeChanged);
    return ([indexed isEqual:uri] || ([title isEqual:name] && duration == 32)) ? file : nil;
}
BOOL SGLosslessStoreHas(NSString *uri, NSString *name) {
    return file && ([indexed isEqual:uri] || [title isEqual:name]);
}
BOOL SGLosslessStoreRemember(NSString *uri, NSString *path) {
    HARNESS_CHECK([path isEqual:file]); ++remembered;
    if ([indexed isEqual:uri]) return YES;
    if (!storeWritable) return NO;
    indexed = uri; ++revision; schedule(dispatch_get_main_queue(), storeChanged);
    return YES;
}
// Shared/LosslessAddons, which the coordinator tells about songs and files, is not part of this harness.
void SGLosslessAddonsReconcile(SPTPlayerState *s) {}
void SGLosslessAddonsFileFailed(NSString *uri, NSString *path) {}
void SGLosslessAddonsPlaying(NSString *uri, NSString *path, double seconds) {}

static NSMutableArray<dispatch_block_t> *mainQ, *storeQ, *workers;
static dispatch_queue_t storeQueue;
static void schedule(dispatch_queue_t q, dispatch_block_t b) {
    if (!mainQ) mainQ = [NSMutableArray new];
    if (!storeQ) storeQ = [NSMutableArray new];
    if (!workers) workers = [NSMutableArray new];
    [(q == dispatch_get_main_queue() ? mainQ : q == storeQueue ? storeQ : workers) addObject:[b copy]];
}
static void step(NSMutableArray *q) {
    HARNESS_CHECK(q.count); dispatch_block_t b = q.firstObject; [q removeObjectAtIndex:0]; b();
}
static void deliverSliceTransition(SGPlayerSourceState toState, BOOL coalescedFollowupSounding);
static void drain(void) {
    for (;;) {
        while (mainQ.count || storeQ.count) step(mainQ.count ? mainQ : storeQ);
        if (autoDeliverAudio && observingSource && sourceState == SGPlayerSourceStateUnknown) {
            deliverSliceTransition(sourceSilent ? SGPlayerSourceStateSilent : SGPlayerSourceStateSounding, NO);
            continue;
        }
        break;
    }
}
static double now;
@interface Clock : NSObject
@property(readonly) double systemUptime;
+ (Clock *)processInfo;
@end
@implementation Clock
+ (Clock *)processInfo { static Clock *c; if (!c) c = [Clock new]; return c; }
- (double)systemUptime { return now; }
@end
@interface Timer : NSObject
@property (nonatomic, assign) double interval;
@property (nonatomic, assign) BOOL repeats;
@property (nonatomic, assign) BOOL invalidated;
@property (nonatomic, copy) void (^block)(Timer *);
+ (Timer *)scheduledTimerWithTimeInterval:(double)t repeats:(BOOL)repeat block:(void (^)(Timer *))b;
- (void)invalidate;
@end
static Timer *reconcileTimer, *retryTimer;
@implementation Timer
+ (Timer *)scheduledTimerWithTimeInterval:(double)t repeats:(BOOL)repeat block:(void (^)(Timer *))b {
    Timer *timer = [Timer new];
    timer.interval = t;
    timer.repeats = repeat;
    timer.block = b;
    if (repeat) {
        HARNESS_CHECK(!reconcileTimer && t == 1.0);
        reconcileTimer = timer;
    } else {
        HARNESS_CHECK(!retryTimer && t >= 0.0 && t <= 2.0);
        retryTimer = timer;
    }
    return timer;
}
- (void)invalidate {
    self.invalidated = YES;
    if (reconcileTimer == self) reconcileTimer = nil;
    if (retryTimer == self) retryTimer = nil;
}
@end
@interface NSUserDefaults (FixtureDomain)
+ (NSUserDefaults *)fixtureDefaults;
@end
@implementation NSUserDefaults (FixtureDomain)
+ (NSUserDefaults *)fixtureDefaults {
    static NSUserDefaults *d;
    if (!d) d = [[NSUserDefaults alloc] initWithSuiteName:NSUUID.UUID.UUIDString];
    return d;
}
@end

#define dispatch_async schedule
#define NSTimer Timer
#define NSProcessInfo Clock
#undef SGLog
#define SGLog(fmt, ...) do { if ([(fmt) hasPrefix:@"lossless: playing "]) ++playingLogs; } while (0)
#import "Lossless.inc"
#define _logos_register_hook _logos_register_hook_source_events
#import "SGSourceEvents.inc"
#undef _logos_register_hook
#undef NSTimer
#undef NSProcessInfo
#define standardUserDefaults fixtureDefaults
#import "LosslessQuality.inc"
#undef standardUserDefaults
#undef dispatch_async

static void report(void) {
    [sourceEventsObserver playerStateDidReport:state];
    [observer playerStateDidReport:state];
}
static void reportReverse(void) {
    [observer playerStateDidReport:state];
    [sourceEventsObserver playerStateDidReport:state];
}
static void notify(NSString *name) { [NSNotificationCenter.defaultCenter postNotificationName:name object:nil]; drain(); }
static void member(void) { ++revision; storeChanged(); drain(); }
static void succeed(void) { anchorOK = YES; step(workers); drain(); }
static void fail(void) { anchorOK = NO; step(workers); drain(); }
static void fireReconcile(double seconds) {
    now += seconds;
    HARNESS_CHECK(reconcileTimer && reconcileTimer.repeats && reconcileTimer.interval == 1.0);
    ++reconcileTimerFires;
    Timer *t = reconcileTimer;
    t.block(t);
    drain();
}
static void fireRetry(double seconds) {
    now += seconds;
    HARNESS_CHECK(retryTimer && !retryTimer.repeats && retryTimer.interval >= 0.0 && retryTimer.interval <= 2.0);
    ++retryTimerFires;
    Timer *t = retryTimer;
    retryTimer = nil;
    t.block(t);
    drain();
}

static void metadataAndMembership(SPTPlayerTrack *next) {
    state.track.URI = next.URI = indexed = @"B";
    state.track.trackTitle = next.trackTitle = nil;
    state.duration = 0;
    file = @(__FILE__);
    report(); drain(); succeed();
    HARNESS_CHECK(cell == 1 && wifi == 1);
    NSUInteger originalWrites = writes;
    cell = 4;
    next.trackTitle = @"Late title";
    report(); drain();
    HARNESS_CHECK(cell == 4 && writes == originalWrites);

    uint64_t active = currentToken;
    state.track.trackTitle = @"Late title"; state.duration = 32;
    report();
    HARNESS_CHECK(active && currentToken == active);
    drain(); HARNESS_CHECK(currentToken == active && !workers.count);

    state.isPaused = YES; report(); drain();
    state.isPaused = NO; report(); drain();
    NSUInteger saved = remembered, logged = playingLogs;
    step(workers);
    file = nil; ++revision; storeChanged();
    step(mainQ);
    HARNESS_CHECK(playingLogs == logged);
    drain(); HARNESS_CHECK(remembered == saved);

    file = @(__FILE__); member();
    step(workers); step(mainQ);
    HARNESS_CHECK(playingLogs == logged);
    file = nil; ++revision; storeChanged();
    drain(); HARNESS_CHECK(remembered == saved && playingLogs == logged);

    for (int armed = 1; armed >= 0; --armed) {
        watchArmed = armed; notify(UIApplicationWillEnterForegroundNotification);
        for (int i = 0; i < 3; ++i) { ++state.position; report(); drain(); HARNESS_CHECK(!storeQ.count); }
    }
    watchArmed = YES; file = @(__FILE__);
    [observer playerStateDidChange:state]; drain();
    HARNESS_CHECK(workers.count == 1);
    file = nil; member(); fail();
    watchArmed = NO; notify(UIApplicationWillEnterForegroundNotification);
    watchArmed = YES; file = @(__FILE__); notify(UIApplicationWillEnterForegroundNotification);
    HARNESS_CHECK(workers.count == 1);
    file = nil; member(); fail();
}

static void beginMatch(NSString *uri, NSString *path) {
    file = path; indexed = nil; anchorOK = YES;
    state.track.URI = uri; state.track.trackTitle = title; state.duration = 32;
    report(); drain();
    HARNESS_CHECK(currentToken && workers.count == 1);
}

static void rememberDuringCapture(NSString *directory) {
    NSString *original = [directory stringByAppendingPathComponent:@"original.flac"];
    NSString *other = [directory stringByAppendingPathComponent:@"other.flac"];
    NSData *sample = [@"recording" dataUsingEncoding:NSUTF8StringEncoding];
    HARNESS_CHECK([sample writeToFile:original atomically:YES]);
    HARNESS_CHECK([sample writeToFile:other atomically:YES]);
    NSUInteger saved = remembered, logged = playingLogs;

    beginMatch(@"unindexed", original);
    uint64_t token = currentToken;
    NSUInteger admitted = admissions;
    member(); succeed();
    HARNESS_CHECK(remembered == saved + 1 && [indexed isEqual:@"unindexed"] && playingLogs == logged + 1);
    HARNESS_CHECK(currentToken == token && admissions == admitted);

    beginMatch(@"metadata", original);
    token = currentToken; admitted = admissions;
    state.track.trackTitle = title = @"Corrected title"; report();
    step(mainQ); // Queue the new metadata lookup on storeQ before worker success reaches main.
    step(workers); step(mainQ); // Success while the new metadata lookup is still queued.
    HARNESS_CHECK(playingLogs == logged + 1);
    drain();
    HARNESS_CHECK(remembered == saved + 2 && [indexed isEqual:@"metadata"] && playingLogs == logged + 2);
    HARNESS_CHECK(currentToken == token && admissions == admitted);

    saved = remembered; logged = playingLogs;
    beginMatch(@"superseded", original);
    step(workers); step(mainQ);
    file = other; // A different winner; the original recording still exists, unchanged.
    drain(); HARNESS_CHECK(remembered == saved && playingLogs == logged);

    beginMatch(@"replaced", original);
    token = currentToken;
    step(workers); step(mainQ);
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:original];
    HARNESS_CHECK(handle);
    [handle seekToEndOfFile]; [handle writeData:sample]; [handle closeFile];
    drain(); HARNESS_CHECK(remembered == saved && playingLogs == logged);
    member(); HARNESS_CHECK(currentToken != token && workers.count == 1);
    step(workers); step(mainQ);
    HARNESS_CHECK([NSFileManager.defaultManager removeItemAtPath:original error:NULL]);
    file = nil;
    drain(); HARNESS_CHECK(remembered == saved && playingLogs == logged);

    beginMatch(@"write failure", other);
    storeWritable = NO; succeed(); storeWritable = YES;
    HARNESS_CHECK(remembered == saved + 1 && !indexed && playingLogs == logged);
    file = nil; member();
}

static void reconciliationAndEvents(void) {
    SPTEsperantoPlayer *player = [SPTEsperantoPlayer new];
    state.options = [SPTPlayerOptions new];
    state.track.URI = indexed = @"seek-track";
    state.track.trackTitle = @"Seek";
    state.duration = 200;
    state.position = audioPosition = 10;
    state.isPlaying = YES;
    state.isPaused = NO;
    state.playbackSpeed = 1;
    sourceSilent = NO;
    file = @(__FILE__);
    sourceEventsObserver = [SGSourceEvents new];
    report(); drain(); succeed();
    HARNESS_CHECK(currentToken && !workers.count && reconcileTimer && !retryTimer && fabs(lastAnchorHint - 10.0) < 1e-6);

    // 1a. Prompt stale-then-confirmed report (SGSourceEvents before coordinator):
    // seek command immediately invalidates render epoch; stale report coalesces without a second
    // pre-seek reserve; confirmed report jumps epoch and anchors once at the reported position,
    // and the superseded worker cannot commit or consume failure budget.
    NSUInteger prior = admissions;
    uint64_t beforeEpoch = epoch;
    [anchorHints removeAllObjects];
    [player seekTo:50.0 relative:0 options:nil creatorTimestampPositionMs:0];
    audioPosition = 50.0;
    HARNESS_CHECK(epoch == beforeEpoch + 1 && !currentToken && admissions == prior);
    now += 0.05; state.position = 10.05; report(); drain();
    HARNESS_CHECK(epoch == beforeEpoch + 1 && currentToken && admissions == prior + 1 && workers.count == 1);
    now += 0.1; state.position = audioPosition = 50.1; report(); drain();
    HARNESS_CHECK(epoch == beforeEpoch + 2 && currentToken && admissions == prior + 2 && workers.count == 2);
    uint64_t postSeekToken = currentToken;
    // Superseded pre-seek worker completes first: ignored, does not retire post-seek token or schedule retry.
    anchorOK = YES; step(workers); drain();
    HARNESS_CHECK(currentToken == postSeekToken && !retryTimer && workers.count == 1);
    succeed();
    HARNESS_CHECK(currentToken == postSeekToken && !workers.count && !retryTimer);
    HARNESS_CHECK(anchorHints.count == 2 && fabs(anchorHints[0].doubleValue - 10.05) < 1e-6 && fabs(anchorHints[1].doubleValue - 50.1) < 1e-6);

    // 1b. Prompt stale-then-confirmed report (coordinator BEFORE SGSourceEvents):
    // Because report reconciliation runs after publish observers finish, reverse order produces
    // identical reservation count (1 post-seek reservation, not 2) and post-seek hint.
    prior = admissions; beforeEpoch = epoch;
    [anchorHints removeAllObjects];
    [player seekTo:90.0 relative:0 options:nil creatorTimestampPositionMs:0];
    audioPosition = 90.0;
    HARNESS_CHECK(epoch == beforeEpoch + 1 && !currentToken && admissions == prior);
    now += 0.05; state.position = 50.15; reportReverse(); drain();
    HARNESS_CHECK(epoch == beforeEpoch + 1 && currentToken && admissions == prior + 1 && workers.count == 1);
    // Retire the pre-seek attempt (simulating failure/silence) so _token == 0 before the confirmed report arrives.
    fail();
    HARNESS_CHECK(!currentToken && !workers.count && retryTimer);
    now += 0.1; state.position = audioPosition = 90.1; reportReverse(); drain();
    HARNESS_CHECK(epoch == beforeEpoch + 2 && currentToken && admissions == prior + 2 && workers.count == 1 && !retryTimer);
    succeed();
    HARNESS_CHECK(currentToken && !workers.count && fabs(lastAnchorHint - 90.1) < 1e-6);

    // 2a. Silence -> sound before report (short silence before 1 Hz tick):
    // Sound return does not by itself authorize a pre-seek hint attempt; confirmed report anchors once.
    prior = admissions; beforeEpoch = epoch;
    sourceSilent = YES;
    SGPlayerInvalidateSource();
    HARNESS_CHECK(epoch == beforeEpoch + 1 && !currentToken && admissions == prior && !workers.count);
    sourceSilent = NO;
    SGPlayerInvalidateSource();
    audioPosition = 120.0;
    drain();
    HARNESS_CHECK(epoch == beforeEpoch + 2 && !currentToken && admissions == prior && !workers.count);
    now += 0.15; state.position = 120.0; reportReverse(); drain();
    HARNESS_CHECK(epoch == beforeEpoch + 3 && currentToken && admissions == prior + 1 && workers.count == 1);
    succeed();
    HARNESS_CHECK(currentToken && !workers.count && fabs(lastAnchorHint - 120.0) < 1e-6);

    // 2b. Sustained silence -> 1 Hz timer stops, zero wakeups/attempts -> sound return before report stays quiet.
    prior = admissions; beforeEpoch = epoch;
    sourceSilent = YES;
    SGPlayerInvalidateSource();
    HARNESS_CHECK(!currentToken && admissions == prior && !workers.count);
    fireReconcile(1.0);
    HARNESS_CHECK(!reconcileTimer && !retryTimer && !currentToken && admissions == prior && !workers.count);
    for (int i = 0; i < 20; ++i) SGPlayerInvalidateSource();
    notify(SGLosslessSourceDidChange);
    now += 1.0; state.position = 121.0; report(); drain();
    HARNESS_CHECK(!reconcileTimer && !retryTimer && !currentToken && admissions == prior && !workers.count);
    sourceSilent = NO;
    deliverSliceTransition(SGPlayerSourceStateSounding, NO);
    drain();
    HARNESS_CHECK(!reconcileTimer && !retryTimer && !currentToken && admissions == prior && !workers.count);
    now += 0.2; state.position = audioPosition = 135.0; report(); drain();
    HARNESS_CHECK(reconcileTimer && !retryTimer && currentToken && admissions == prior + 1 && workers.count == 1);
    succeed();
    HARNESS_CHECK(currentToken && !workers.count && fabs(lastAnchorHint - 135.0) < 1e-6);

    // 3a. Concurrent bare invalidation interleaved with command ingress:
    // neither invalidation is tagged or ignored; old worker cannot commit or retire newer owner.
    prior = admissions; beforeEpoch = epoch;
    SGPlayerInvalidateSource();
    [player seekTo:150.0 relative:0 options:nil creatorTimestampPositionMs:0];
    SGPlayerInvalidateSource();
    audioPosition = 150.0;
    HARNESS_CHECK(epoch == beforeEpoch + 3 && !currentToken);
    drain();
    HARNESS_CHECK(admissions == prior + 1 && workers.count == 1);
    uint64_t staleToken = currentToken;
    now += 0.1; state.position = 150.0; report(); drain();
    HARNESS_CHECK(epoch == beforeEpoch + 4 && currentToken && currentToken != staleToken && admissions == prior + 2 && workers.count == 2);
    uint64_t freshToken = currentToken;
    // Old worker finishes after newer owner took over: ignored.
    anchorOK = NO; step(workers); drain();
    HARNESS_CHECK(currentToken == freshToken && !retryTimer && workers.count == 1);
    succeed();
    HARNESS_CHECK(currentToken == freshToken && !workers.count && fabs(lastAnchorHint - 150.0) < 1e-6);

    // 3b. Concurrent bare invalidation interleaved with reservation:
    // (i) silence enters during reserve -> cancelled immediately, no worker, 1 Hz timer stopped.
    prior = admissions;
    onReserveBeforeEpoch = ^{ sourceSilent = YES; deliverSliceTransition(SGPlayerSourceStateSilent, NO); };
    SGPlayerInvalidateSource();
    fireReconcile(1.0);
    HARNESS_CHECK(admissions == prior + 1 && !currentToken && !workers.count && !reconcileTimer && !retryTimer);
    sourceSilent = NO;
    deliverSliceTransition(SGPlayerSourceStateSounding, NO);
    now += 0.1; state.position = audioPosition = 151.0; report(); drain();
    succeed();
    HARNESS_CHECK(currentToken && reconcileTimer && !workers.count);

    // (ii) non-silent bare invalidation right after reserve returns -> cancelled immediately, no doomed worker;
    // re-arms observation without keeping a timer in Unknown and recovers cleanly on the next sounding slice.
    prior = admissions; beforeEpoch = epoch;
    autoDeliverAudio = NO;
    onReserveAfterEpoch = ^{ SGPlayerInvalidateSource(); };
    SGPlayerInvalidateSource();
    fireReconcile(1.0);
    HARNESS_CHECK(observingSource && !reconcileTimer && !retryTimer && !workers.count);
    deliverSliceTransition(SGPlayerSourceStateSounding, NO);
    drain();
    HARNESS_CHECK(epoch == beforeEpoch + 2 && admissions == prior + 1 && !currentToken && !workers.count
                  && !reconcileTimer && !retryTimer && observingSource && waitCallback);
    deliverSliceTransition(SGPlayerSourceStateSounding, NO);
    drain();
    HARNESS_CHECK(admissions == prior + 2 && currentToken && workers.count == 1 && reconcileTimer);
    autoDeliverAudio = YES;
    succeed();
    HARNESS_CHECK(currentToken && !workers.count);

    // 4a. Report-only remote seek (no command, both observer orders): invalidates immediately, anchors at reported position.
    prior = admissions; beforeEpoch = epoch;
    now += 0.2; state.position = audioPosition = 30.0; report(); drain();
    HARNESS_CHECK(epoch == beforeEpoch + 1 && currentToken && admissions == prior + 1 && workers.count == 1);
    succeed();
    HARNESS_CHECK(currentToken && !workers.count && fabs(lastAnchorHint - 30.0) < 1e-6);

    prior = admissions; beforeEpoch = epoch;
    now += 0.2; state.position = audioPosition = 70.0; reportReverse(); drain();
    HARNESS_CHECK(epoch == beforeEpoch + 1 && currentToken && admissions == prior + 1 && workers.count == 1);
    succeed();
    HARNESS_CHECK(currentToken && !workers.count && fabs(lastAnchorHint - 70.0) < 1e-6);

    // 4b. Report-only remote seek immediately after a no-op command: no time window swallows it.
    prior = admissions;
    [player seekTo:70.0 relative:0 options:nil creatorTimestampPositionMs:0];
    drain(); succeed();
    HARNESS_CHECK(currentToken && admissions == prior + 1 && fabs(lastAnchorHint - 70.0) < 1e-6);
    uint64_t afterNoopEpoch = epoch;
    now += 0.2; state.position = audioPosition = 160.0; report(); drain();
    HARNESS_CHECK(epoch == afterNoopEpoch + 1 && currentToken && admissions == prior + 2 && workers.count == 1);
    succeed();
    HARNESS_CHECK(currentToken && !workers.count && fabs(lastAnchorHint - 160.0) < 1e-6);

    // 4c. Report-only remote seek immediately after a relative command (e.g. rewind): no time window swallows it.
    prior = admissions;
    state.position = audioPosition = 0.0; report(); drain(); succeed();
    prior = admissions;
    [player seekTo:-15.0 relative:2 options:nil creatorTimestampPositionMs:0];
    drain(); succeed();
    HARNESS_CHECK(currentToken && admissions == prior + 1 && fabs(lastAnchorHint - 0.0) < 1e-6);
    uint64_t afterRelativeEpoch = epoch;
    now += 0.2; state.position = audioPosition = 175.0; reportReverse(); drain();
    HARNESS_CHECK(epoch == afterRelativeEpoch + 1 && currentToken && admissions == prior + 2 && workers.count == 1);
    succeed();
    HARNESS_CHECK(currentToken && !workers.count && fabs(lastAnchorHint - 175.0) < 1e-6);

    audioPosition = NAN;
    sourceEventsObserver = nil;
    file = nil; indexed = nil; member();
    HARNESS_CHECK(!reconcileTimer && !retryTimer);
}

static void deliverSliceTransition(SGPlayerSourceState toState, BOOL coalescedFollowupSounding) {
    if (!observingSource && !reservedEpoch) return;
    SGPlayerSourceState fromState = sourceState;
    if (fromState == SGPlayerSourceStateUnknown && toState == SGPlayerSourceStateSounding) {
        sourceState = SGPlayerSourceStateSounding;
        uint64_t soundedLife = sourceTokenLife();
        if (observingSource && waitCallback && waitingLifetime == soundedLife) {
            BOOL (^wake)(uint64_t) = waitCallback;
            waitCallback = nil;
            schedule(dispatch_get_main_queue(), ^{
                if (!wake(soundedLife)) {
                    observingSource = NO;
                    waitingLifetime = 0;
                    maybeResetClassification();
                }
            });
        }
        return;
    }
    if (toState == SGPlayerSourceStateSilent) {
        sourceState = SGPlayerSourceStateSilent;
        sourceSawSilence = YES;
        SGPlayerInvalidateSource();
        if (coalescedFollowupSounding) {
            // Silent -> Sounding coalesced before async delivery: first-sounding mark is 0.
            sourceState = SGPlayerSourceStateSounding;
            SGPlayerInvalidateSource();
        }
        waitCallback = nil;
        return;
    }
    if (fromState == SGPlayerSourceStateSilent && toState == SGPlayerSourceStateSounding) {
        sourceState = SGPlayerSourceStateSounding;
        SGPlayerInvalidateSource();
        waitCallback = nil;
    }
}

static void firstSliceClassification(void) {
    autoDeliverAudio = NO;
    sourceEventsObserver = [SGSourceEvents new];
    state.options = [SPTPlayerOptions new];
    state.isPlaying = YES;
    state.isPaused = NO;
    state.playbackSpeed = 1;
    sing = NO;
    file = @(__FILE__);

    // 1. Unconfirmed path does NOT arm observation, workers, or timers.
    sourceState = SGPlayerSourceStateUnknown;
    sourceSawSilence = NO;
    ++sourceLife;
    NSUInteger arms0 = observeArmCount, adm0 = admissions;
    state.track.URI = indexed = @"l01-cold-silent";
    state.track.trackTitle = @"L01";
    state.duration = 200;
    state.position = audioPosition = 0.0;
    report();
    step(mainQ); // reconcile starts async store lookup (_confirmed == NO)
    HARNESS_CHECK(observeArmCount == arms0 && !observingSource && admissions == adm0 && !workers.count && !reconcileTimer && !retryTimer);
    drain(); // store confirms path -> now arms observation on Unknown
    HARNESS_CHECK(observeArmCount == arms0 + 1 && observingSource && admissions == adm0 && !workers.count && !reconcileTimer && !retryTimer);

    // 2. Cold silent: first slice is Silent -> 0 workers, 0 timers armed/fired; observer stays armed without wake.
    NSUInteger recFires0 = reconcileTimerFires, retFires0 = retryTimerFires;
    deliverSliceTransition(SGPlayerSourceStateSilent, NO);
    drain();
    HARNESS_CHECK(observingSource && sourceState == SGPlayerSourceStateSilent && !waitCallback
                  && admissions == adm0 && !workers.count && !reconcileTimer && !retryTimer);
    HARNESS_CHECK(reconcileTimerFires == recFires0 && retryTimerFires == retFires0);
    // Two ordinary reports during the same silence must keep Silent observed WITHOUT resetting to Unknown or re-arming a wake.
    now += 0.2; state.position = 0.2; report(); drain();
    HARNESS_CHECK(observingSource && sourceState == SGPlayerSourceStateSilent && !waitCallback
                  && admissions == adm0 && !workers.count && !reconcileTimer && !retryTimer);
    now += 0.2; state.position = 0.4; report(); drain();
    HARNESS_CHECK(observingSource && sourceState == SGPlayerSourceStateSilent && !waitCallback
                  && admissions == adm0 && !workers.count && !reconcileTimer && !retryTimer);

    // 3. Silent -> Sounding before seek report: must NOT schedule reconcile or authorize pre-seek hint.
    audioPosition = 60.0;
    deliverSliceTransition(SGPlayerSourceStateSounding, NO);
    drain();
    HARNESS_CHECK(sourceState == SGPlayerSourceStateSounding && admissions == adm0 && !workers.count && !reconcileTimer && !retryTimer);
    // Once the seek report arrives, anchors once at post-seek hint.
    now += 0.2; state.position = 60.0; report(); drain();
    HARNESS_CHECK(admissions == adm0 + 1 && workers.count == 1 && reconcileTimer && !retryTimer);
    succeed();
    HARNESS_CHECK(currentToken && !workers.count && fabs(lastAnchorHint - 60.0) < 1e-6);

    // 4. Cold sounding without another report: Unknown -> Sounding schedules one ordinary reconcile and admits 1 worker.
    SGLosslessCancel(currentToken, NO);
    adm0 = admissions; arms0 = observeArmCount;
    state.track.URI = indexed = @"l01-cold-sounding";
    state.position = audioPosition = 5.0;
    report(); drain();
    HARNESS_CHECK(observeArmCount == arms0 + 1 && observingSource && admissions == adm0 && !workers.count && !reconcileTimer && !retryTimer);
    deliverSliceTransition(SGPlayerSourceStateSounding, NO);
    drain(); // NO second report()!
    HARNESS_CHECK(admissions == adm0 + 1 && workers.count == 1 && reconcileTimer && !retryTimer);
    succeed();
    HARNESS_CHECK(currentToken && !workers.count && fabs(lastAnchorHint - 5.0) < 1e-6);

    // 5. Async-coalesced Unknown -> Silent -> Sounding before seek report: must NOT authorize pre-seek hint.
    SGLosslessCancel(currentToken, NO);
    adm0 = admissions; arms0 = observeArmCount;
    state.track.URI = indexed = @"l01-coalesced";
    state.position = 12.0;
    audioPosition = 95.0;
    report(); drain();
    HARNESS_CHECK(observeArmCount == arms0 + 1 && observingSource && admissions == adm0 && !workers.count && !reconcileTimer && !retryTimer);
    deliverSliceTransition(SGPlayerSourceStateSilent, YES);
    drain();
    HARNESS_CHECK(!waitCallback && admissions == adm0 && !workers.count && !reconcileTimer && !retryTimer);
    now += 0.2; state.position = 95.0; report(); drain();
    HARNESS_CHECK(admissions == adm0 + 1 && workers.count == 1 && reconcileTimer && !retryTimer);
    succeed();
    HARNESS_CHECK(currentToken && !workers.count && fabs(lastAnchorHint - 95.0) < 1e-6);

    // 6. Obsolete wake after lifetime change: queued Unknown -> Sounding wake must NOT admit work for new source.
    SGLosslessCancel(currentToken, NO);
    adm0 = admissions; arms0 = observeArmCount;
    state.track.URI = indexed = @"l01-obsolete-wake";
    state.position = audioPosition = 20.0;
    report(); drain();
    HARNESS_CHECK(observeArmCount == arms0 + 1 && observingSource && admissions == adm0 && !workers.count);
    deliverSliceTransition(SGPlayerSourceStateSounding, NO);
    // Before mainQ runs the wake, selected source lifetime changes and resets to Unknown.
    ++sourceLife;
    sourceSawSilence = NO;
    sourceState = SGPlayerSourceStateUnknown;
    drain();
    HARNESS_CHECK(!observingSource && admissions == adm0 && !workers.count && !reconcileTimer && !retryTimer);

    // 7 (L01-02). Retry after failure: cancel resets to Unknown -> NEVER arm retryTimer or retain reconcileTimer
    // while Unknown/Silent; arm backoff timer once Sounding, cap at 3 attempts, and stop all timers on exhaustion.
    adm0 = admissions;
    state.track.URI = indexed = @"l01-retry-unknown";
    state.position = audioPosition = 30.0;
    report(); drain();
    deliverSliceTransition(SGPlayerSourceStateSounding, NO); drain();
    HARNESS_CHECK(admissions == adm0 + 1 && workers.count == 1);
    // Attempt 1 fails -> cancel resets to Unknown: ZERO timers while Unknown, observation re-armed!
    fail();
    HARNESS_CHECK(sourceState == SGPlayerSourceStateUnknown);
    HARNESS_CHECK(!retryTimer && !reconcileTimer && observingSource && waitCallback && !workers.count);
    // Once first sound arrives, source is Sounding -> 2 s retryTimer arms!
    deliverSliceTransition(SGPlayerSourceStateSounding, NO); drain();
    HARNESS_CHECK(retryTimer && fabs(retryTimer.interval - 2.0) < 1e-6 && reconcileTimer && !workers.count);
    // 1 Hz reconcile during backoff must NOT clear _failures or cancel retryTimer!
    fireReconcile(1.0);
    HARNESS_CHECK(retryTimer && !workers.count);
    fireRetry(1.0);
    HARNESS_CHECK(admissions == adm0 + 2 && workers.count == 1 && !retryTimer);
    // Attempt 2 fails -> Unknown (ZERO timers); sound arrives 0.5 s later -> 1.5 s remaining backoff.
    fail();
    HARNESS_CHECK(sourceState == SGPlayerSourceStateUnknown && !retryTimer && !reconcileTimer && observingSource && waitCallback);
    now += 0.5;
    deliverSliceTransition(SGPlayerSourceStateSounding, NO); drain();
    HARNESS_CHECK(retryTimer && fabs(retryTimer.interval - 1.5) < 1e-6 && reconcileTimer && !workers.count);
    fireRetry(1.5);
    HARNESS_CHECK(admissions == adm0 + 3 && workers.count == 1 && !retryTimer);
    // Attempt 3 fails -> retries exhausted: ZERO timers and NO observation in Unknown!
    uint64_t exhaustedEpoch = epoch;
    fail();
    HARNESS_CHECK(sourceState == SGPlayerSourceStateUnknown);
    HARNESS_CHECK(!retryTimer && !reconcileTimer && !observingSource && !workers.count);
    // Another report on the same epoch (position advanced with wall clock) must NOT restart timers or observation.
    state.position = audioPosition = 34.0;
    report(); drain();
    HARNESS_CHECK(epoch == exhaustedEpoch && !retryTimer && !reconcileTimer && !observingSource && admissions == adm0 + 3 && !workers.count);

    // 7b (L01-01). Seek / source invalidation while anchored retires reservation & resets to Unknown:
    // reconcile must retire stale _token AND re-arm observation cleanly so first sound admits without another report.
    adm0 = admissions;
    state.track.URI = indexed = @"l01-rearm-after-invalidation";
    state.position = audioPosition = 40.0;
    report(); drain();
    deliverSliceTransition(SGPlayerSourceStateSounding, NO); drain();
    succeed();
    HARNESS_CHECK(currentToken && reconcileTimer && !retryTimer);
    // Bare invalidation / route change / seek drops reservation -> resets to Unknown.
    SGPlayerInvalidateSource();
    HARNESS_CHECK(!currentToken && sourceState == SGPlayerSourceStateUnknown);
    notify(SGLosslessSourceDidChange);
    // Coordinator retired stale _token, re-armed observation in Unknown, and stopped timers.
    HARNESS_CHECK(observingSource && waitCallback && !reconcileTimer && !retryTimer && !workers.count);
    // First sound arrives WITHOUT another player report -> admits cleanly!
    deliverSliceTransition(SGPlayerSourceStateSounding, NO); drain();
    HARNESS_CHECK(admissions == adm0 + 2 && workers.count == 1 && reconcileTimer && !retryTimer);
    succeed();
    HARNESS_CHECK(currentToken && !workers.count);

    // 7c (L01-03). First-sounding wake superseded by Silent -> Sounding BEFORE queued reconcile runs on main:
    // must NOT authorize pre-seek hint without a fresh report.
    SGLosslessCancel(currentToken, NO);
    adm0 = admissions;
    state.track.URI = indexed = @"l01-superseded-wake";
    state.position = 10.0;
    audioPosition = 10.0;
    report(); drain();
    HARNESS_CHECK(observingSource && waitCallback && !reconcileTimer && !retryTimer);
    // First sounding slice queues wake(L) on mainQ; step once so wake runs and queues reconcile on mainQ.
    deliverSliceTransition(SGPlayerSourceStateSounding, NO);
    step(mainQ);
    HARNESS_CHECK(mainQ.count == 1 && admissions == adm0 && !workers.count);
    // Before queued reconcile runs, render thread sees Sounding -> Silent -> Sounding at post-seek position!
    audioPosition = 75.0;
    deliverSliceTransition(SGPlayerSourceStateSilent, NO);
    deliverSliceTransition(SGPlayerSourceStateSounding, NO);
    drain(); // Runs the queued first-sound reconcile: MUST reject pre-seek admission!
    HARNESS_CHECK(admissions == adm0 && !workers.count && !reconcileTimer && !retryTimer);
    // Post-seek report arrives -> anchors once at 75.0.
    now += 0.2; state.position = 75.0; report(); drain();
    if (observingSource && sourceState == SGPlayerSourceStateUnknown) {
        deliverSliceTransition(SGPlayerSourceStateSounding, NO); drain();
    }
    HARNESS_CHECK(admissions == adm0 + 1 && workers.count == 1 && reconcileTimer && !retryTimer);
    succeed();
    HARNESS_CHECK(currentToken && !workers.count && fabs(lastAnchorHint - 75.0) < 1e-6);

    // 7d (L01-03 retry backoff 1 Hz timer). During first-sound retry backoff, Silent -> Sounding changes epoch+life:
    // the 1 Hz reconcile timer MUST retain wake authorization and reject admission instead of clearing backoff and reserving pre-seek hint.
    SGLosslessCancel(currentToken, NO);
    adm0 = admissions;
    state.track.URI = indexed = @"l01-backoff-1hz";
    state.position = audioPosition = 25.0;
    report(); drain();
    deliverSliceTransition(SGPlayerSourceStateSounding, NO); drain();
    HARNESS_CHECK(admissions == adm0 + 1 && workers.count == 1);
    fail();
    HARNESS_CHECK(sourceState == SGPlayerSourceStateUnknown && !retryTimer && !reconcileTimer && observingSource && waitCallback);
    deliverSliceTransition(SGPlayerSourceStateSounding, NO); drain();
    HARNESS_CHECK(retryTimer && reconcileTimer && !workers.count && admissions == adm0 + 1);
    // Silent -> Sounding moves audio to post-seek position before any fresh report arrives.
    audioPosition = 110.0;
    deliverSliceTransition(SGPlayerSourceStateSilent, NO);
    deliverSliceTransition(SGPlayerSourceStateSounding, NO);
    // 1 Hz timer fires first: must reject superseded wake without reserving at stale 25.0 s!
    fireReconcile(1.0);
    HARNESS_CHECK(admissions == adm0 + 1 && !workers.count && !reconcileTimer && !retryTimer && !currentToken);
    // Fresh post-seek report arrives -> admits and anchors at 110.0 s.
    now += 0.2; state.position = 110.0; report(); drain();
    if (observingSource && sourceState == SGPlayerSourceStateUnknown) {
        deliverSliceTransition(SGPlayerSourceStateSounding, NO); drain();
    }
    HARNESS_CHECK(admissions == adm0 + 2 && workers.count == 1 && reconcileTimer && !retryTimer);
    succeed();
    HARNESS_CHECK(currentToken && !workers.count && fabs(lastAnchorHint - 110.0) < 1e-6);

    // 7e (L01-03 post-reserve epoch mismatch). If epoch advances during first-sound SGLosslessReserve,
    // reject reservation immediately and re-arm Unknown observation instead of committing stale pre-seek hint.
    SGLosslessCancel(currentToken, NO);
    adm0 = admissions;
    state.track.URI = indexed = @"l01-reserve-epoch-mismatch";
    state.position = audioPosition = 42.0;
    report(); drain();
    HARNESS_CHECK(observingSource && waitCallback && !reconcileTimer && !retryTimer);
    onReserveBeforeEpoch = ^{ SGPlayerInvalidateSource(); };
    deliverSliceTransition(SGPlayerSourceStateSounding, NO); drain();
    HARNESS_CHECK(admissions == adm0 + 1 && !currentToken && !workers.count && !reconcileTimer && !retryTimer
                  && observingSource && waitCallback && sourceState == SGPlayerSourceStateUnknown);
    // Subsequent sounding slice recovers cleanly without an extra report.
    deliverSliceTransition(SGPlayerSourceStateSounding, NO); drain();
    HARNESS_CHECK(admissions == adm0 + 2 && currentToken && workers.count == 1 && reconcileTimer && !retryTimer);
    succeed();
    HARNESS_CHECK(currentToken && !workers.count);

    // 8. Ineligible (paused / speed / Sing) does not arm observation, and unobserved slices stay Unknown.
    arms0 = observeArmCount;
    state.isPaused = YES; report(); drain();
    HARNESS_CHECK(observeArmCount == arms0 && !observingSource && !reconcileTimer && !retryTimer);
    deliverSliceTransition(SGPlayerSourceStateSounding, NO);
    HARNESS_CHECK(sourceState == SGPlayerSourceStateUnknown);
    state.isPaused = NO; state.playbackSpeed = 1.5; report(); drain();
    HARNESS_CHECK(observeArmCount == arms0 && !observingSource && !reconcileTimer && !retryTimer);
    state.playbackSpeed = 1; sing = YES; report(); drain();
    HARNESS_CHECK(observeArmCount == arms0 && !observingSource && !reconcileTimer && !retryTimer);
    sing = NO;

    autoDeliverAudio = YES;
    audioPosition = NAN;
    sourceEventsObserver = nil;
    file = nil; indexed = nil; member();
    HARNESS_CHECK(!observingSource && !reconcileTimer && !retryTimer);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (getenv("LOSSLESS_OFF")) {
            HARNESS_CHECK(!mainQ.count && !storeQ.count && !workers.count);
            HARNESS_CHECK(!observer && !reconcileTimer && !retryTimer && !admissions);
            uint64_t before = epoch;
            SPTEsperantoPlayer *player = [SPTEsperantoPlayer new];
            [player seekTo:50.0 relative:0 options:nil creatorTimestampPositionMs:0];
            [player skipToNextTrackWithOptions:nil track:nil loggingParams:nil];
            [player stop];
            HARNESS_CHECK(epoch == before && !reconcileTimer && !retryTimer && !admissions);
            puts("PASS lossless off (no coordinator, no hooks, no timer)");
            return 0;
        }
        mainQ = [NSMutableArray new]; storeQ = [NSMutableArray new]; workers = [NSMutableArray new];
        anchorHints = [NSMutableArray new];
        sg_storeQueue = storeQueue = dispatch_queue_create("fixture.store", 0);
        preferences = [SPTPreferences new];
        state = [SPTPlayerState new]; state.track = [SPTPlayerTrack new]; state.track.URI = @"A";
        file = @(__FILE__); indexed = @"A"; state.isPlaying = YES; state.playbackSpeed = 1;
        SPTPlayerTrack *next = [SPTPlayerTrack new]; next.URI = @"A"; state.future = @[next];
        SGLosslessCoordinator *c = [SGLosslessCoordinator new]; [c start]; drain();
        HARNESS_CHECK(admissions == 1 && workers.count == 1 && writes == 0 && reconcileTimer && !retryTimer);
        state.future = @[]; report(); drain();
        state.future = @[next]; report(); drain();
        loaded = YES; (void)SGSpotifyPreferences(); drain();
        HARNESS_CHECK(cell == 1 && wifi == 1 && writes == 2);
        loaded = NO; state.future = @[]; report(); drain();
        loaded = YES; (void)SGSpotifyPreferences(); drain();
        HARNESS_CHECK(cell == 3 && wifi == 5 && writes == 4);
        state.future = @[next]; report(); drain();
        HARNESS_CHECK(cell == 1 && wifi == 1 && writes == 6);
        state.position += 0.2; report(); drain();
        HARNESS_CHECK(!storeQ.count && !mainQ.count && writes == 6);
        notify(SGPlayerSpeedDidChangeNotification);
        HARNESS_CHECK(currentToken && admissions == 1);
        anchorOK = YES; step(workers); // Committed, success not yet delivered to main.
        state.playbackSpeed = 1.5;
        [NSNotificationCenter.defaultCenter postNotificationName:SGPlayerSpeedDidChangeNotification object:nil];
        dispatch_block_t speed = mainQ.lastObject; [mainQ removeLastObject]; speed(); drain();
        HARNESS_CHECK(!currentToken && !remembered && !playingLogs && !reconcileTimer && !retryTimer);
        state.playbackSpeed = 1; notify(SGPlayerSpeedDidChangeNotification);
        HARNESS_CHECK(admissions == 2 && reconcileTimer && !retryTimer);
        state.playbackSpeed = 2; notify(SGPlayerSpeedDidChangeNotification);
        HARNESS_CHECK(!reconcileTimer && !retryTimer);
        state.playbackSpeed = 1; notify(SGPlayerSpeedDidChangeNotification);
        uint64_t b = currentToken;
        fail(); HARNESS_CHECK(currentToken == b && !remembered && !playingLogs && !retryTimer);
        succeed(); HARNESS_CHECK(remembered == 1 && playingLogs == 1 && reconcileTimer && !retryTimer);
        state.isPaused = YES; report(); drain(); HARNESS_CHECK(!reconcileTimer && !retryTimer && !currentToken);
        state.isPaused = NO; report(); drain(); HARNESS_CHECK(reconcileTimer && !retryTimer && workers.count == 1);
        sing = YES; notify(SGLosslessSourceDidChange); HARNESS_CHECK(!reconcileTimer && !retryTimer && !currentToken);
        sing = NO; notify(SGLosslessSourceDidChange); HARNESS_CHECK(reconcileTimer && !retryTimer);
        fail(); succeed();
        state.playbackSpeed = 1.3; notify(SGPlayerSpeedDidChangeNotification);
        HARNESS_CHECK(!currentToken && !reconcileTimer && !retryTimer);
        indexed = nil; state.playbackSpeed = 1; member();
        HARNESS_CHECK(!workers.count);
        HARNESS_CHECK(!reconcileTimer && !retryTimer);
        HARNESS_CHECK(cell == 3 && wifi == 5);
        next.trackTitle = @"Match"; report(); drain();
        HARNESS_CHECK(cell == 1 && wifi == 1);
        cell = 4; next.trackTitle = @"Other"; report(); drain();
        HARNESS_CHECK(cell == 4 && wifi == 1);
        // Held hits with unchanged URI: metadata first, then a newer store generation.
        state.track.trackTitle = next.trackTitle = @"Match"; state.duration = 32;
        report(); step(mainQ); step(storeQ);
        state.track.trackTitle = next.trackTitle = @"Other"; report();
        NSUInteger prior = admissions;
        drain(); HARNESS_CHECK(admissions == prior && cell == 4 && !reconcileTimer && !retryTimer);
        state.track.trackTitle = next.trackTitle = @"Match"; report(); step(mainQ); step(storeQ);
        file = nil; ++revision; storeChanged(); drain();
        HARNESS_CHECK(admissions == prior && !reconcileTimer && !retryTimer && cell == 4);
        file = @(__FILE__); notify(UIApplicationWillEnterForegroundNotification);
        HARNESS_CHECK(currentToken && workers.count == 1 && cell == 1 && reconcileTimer && !retryTimer);
        b = currentToken; succeed();
        HARNESS_CHECK(currentToken == b && admissions == prior + 1 && !workers.count && reconcileTimer && !retryTimer);
        file = nil; member();
        HARNESS_CHECK(!reconcileTimer && !retryTimer && !currentToken && cell == 4 && wifi == 1);
        state.position += 1; report(); drain(); HARNESS_CHECK(!storeQ.count && !reconcileTimer && !retryTimer);
        file = @(__FILE__); member();
        // A fails after a bare epoch change: old failure is ignored, 1 Hz reconcile recovers with full budget.
        ++epoch; fail(); HARNESS_CHECK(!workers.count && !retryTimer && reconcileTimer);
        fireReconcile(1.0);
        HARNESS_CHECK(workers.count == 1 && !retryTimer);
        // Exact 2-second one-shot retry deadline and 3-attempt budget; 1 Hz reconcile must not bypass backoff.
        prior = admissions;
        fail();
        HARNESS_CHECK(retryTimer && !retryTimer.repeats && retryTimer.interval == 2.0 && reconcileTimer && !workers.count);
        fireReconcile(1.0);
        HARNESS_CHECK(!workers.count && retryTimer && admissions == prior);
        now += 0.99; report(); drain();
        HARNESS_CHECK(!workers.count && retryTimer && admissions == prior);
        fireRetry(0.01);
        HARNESS_CHECK(workers.count == 1 && !retryTimer && admissions == prior + 1);
        fail();
        HARNESS_CHECK(retryTimer && !retryTimer.repeats && retryTimer.interval == 2.0 && !workers.count);
        fireRetry(2.0);
        HARNESS_CHECK(workers.count == 1 && !retryTimer && admissions == prior + 2);
        fail();
        HARNESS_CHECK(!retryTimer && !reconcileTimer && !observingSource && !workers.count);
        report(); drain();
        HARNESS_CHECK(admissions == prior + 2 && !workers.count && !retryTimer && !reconcileTimer);
        // Source invalidation + notification resets budget and recovers cleanly.
        SGPlayerInvalidateSource();
        HARNESS_CHECK(!workers.count && !currentToken);
        notify(SGLosslessSourceDidChange);
        HARNESS_CHECK(admissions == prior + 3 && workers.count == 1 && !retryTimer);
        succeed();
        HARNESS_CHECK(currentToken && !workers.count && reconcileTimer && !retryTimer);
        // Writer failure retires reservation to Unknown, re-observes, schedules 2 s retry on sound, and recovers.
        b = currentToken; currentToken = 0; reservedEpoch = 0; maybeResetClassification();
        [NSNotificationCenter.defaultCenter postNotificationName:SGLosslessWriterFailed object:@(b)];
        drain();
        HARNESS_CHECK(retryTimer && !retryTimer.repeats && retryTimer.interval == 2.0);
        fireRetry(2.0);
        HARNESS_CHECK(currentToken && currentToken != b && workers.count == 1 && !retryTimer);
        // Retry timer cancellation on pause, speed, Sing, track replacement, and file replacement.
        fail(); HARNESS_CHECK(retryTimer);
        Timer *staleTimer = retryTimer;
        state.isPaused = YES; report(); drain();
        HARNESS_CHECK(!retryTimer && !reconcileTimer);
        now += 3; staleTimer.block(staleTimer); drain(); HARNESS_CHECK(!workers.count);
        state.isPaused = NO; report(); drain(); HARNESS_CHECK(workers.count == 1 && reconcileTimer);
        fail(); HARNESS_CHECK(retryTimer);
        staleTimer = retryTimer;
        state.playbackSpeed = 1.5; notify(SGPlayerSpeedDidChangeNotification);
        HARNESS_CHECK(!retryTimer && !reconcileTimer);
        now += 3; staleTimer.block(staleTimer); drain(); HARNESS_CHECK(!workers.count);
        state.playbackSpeed = 1; notify(SGPlayerSpeedDidChangeNotification); HARNESS_CHECK(workers.count == 1 && reconcileTimer);
        fail(); HARNESS_CHECK(retryTimer);
        staleTimer = retryTimer;
        sing = YES; notify(SGLosslessSourceDidChange);
        HARNESS_CHECK(!retryTimer && !reconcileTimer);
        now += 3; staleTimer.block(staleTimer); drain(); HARNESS_CHECK(!workers.count);
        sing = NO; notify(SGLosslessSourceDidChange); HARNESS_CHECK(workers.count == 1 && reconcileTimer);
        fail(); HARNESS_CHECK(retryTimer);
        staleTimer = retryTimer;
        state.track.URI = @"track-replaced"; report(); drain();
        HARNESS_CHECK(!retryTimer && workers.count == 1 && reconcileTimer);
        staleTimer.block(staleTimer); drain(); HARNESS_CHECK(workers.count == 1);
        // File replacement on the same track cancels the pending retry timer and starts fresh.
        fail(); HARNESS_CHECK(retryTimer);
        staleTimer = retryTimer;
        NSString *replacementFile = [[@(argv[0]) stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"replacement.flac"];
        HARNESS_CHECK([[@"replacement" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:replacementFile atomically:YES]);
        file = replacementFile; member();
        HARNESS_CHECK(!retryTimer && workers.count == 1);
        now += 3; staleTimer.block(staleTimer); drain(); HARNESS_CHECK(workers.count == 1);
        fail(); HARNESS_CHECK(retryTimer);
        staleTimer = retryTimer;
        file = nil; member();
        HARNESS_CHECK(!retryTimer && !reconcileTimer && !workers.count);
        now += 3; staleTimer.block(staleTimer); drain(); HARNESS_CHECK(!workers.count);
        metadataAndMembership(next);
        reconciliationAndEvents();
        firstSliceClassification();
        rememberDuringCapture([@(argv[0]) stringByDeletingLastPathComponent]);
        preferences = (id)[WithoutBitrate new];
        NSUInteger previousWrites = writes;
        SGLosslessLowerQuality(YES); report(); drain();
        HARNESS_CHECK(writes == previousWrites && !reconcileTimer && !retryTimer);
        puts("PASS registration, raw repeat, readiness, quality override, eligibility, stale lookups/results, membership, foreground, reconciliation, observer order, silence, races, remote seeks and retry budgets");
    }
    return 0;
}
