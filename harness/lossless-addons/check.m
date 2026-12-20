// Shared/LosslessAddons as the tweak runs it, with the Lossless store, the player and the preferences replaced by
// doubles and the add-ons by mock-addon.py on loopback: the matcher's rules, the 429 rest, and a song found, checked,
// downloaded and handed to the store, with Wait for lossless pausing and resuming around it.
#import "../harness-fail.h"
#import <UIKit/UIKit.h>
#import "Core/SGCore.h"
#import "Core/SGDataRoot.h"
#import "Shared/Player/PlayerState.h"
#import "Shared/Lossless/SGLossless.h"
#import "Shared/Lossless/SGLosslessStore.h"
#import "Shared/LosslessAddons/SGLosslessAddons.h"
#import "Shared/LosslessAddons/SGAddonInternal.h"
#import "Shared/LosslessAddons/SGAddonClient.h"
#import "Shared/LosslessAddons/SGAddonMatcher.h"
#import "Shared/LosslessAddons/SGAddonTransfers.h"

#pragma mark - doubles

@interface SPTPlayerTrack ()
@property (nonatomic, readwrite, strong) id URI;
@property (nonatomic, readwrite, strong) NSString *trackTitle;
@property (nonatomic, readwrite, strong) NSString *artistName;
@property (nonatomic, readwrite, strong) NSDictionary<NSString *, NSString *> *metadata;
@end
@implementation SPTPlayerTrack
@end
@interface SPTPlayerState ()
@property (nonatomic, readwrite, strong) SPTPlayerTrack *track;
@property (nonatomic, readwrite) double position, duration;
@property (nonatomic, readwrite) BOOL isPaused, isPlaying;
@end
@implementation SPTPlayerState
@end

static SPTPlayerState *playing;
static NSMutableDictionary<NSString *, NSNumber *> *prefs;
static NSArray<SGAddon *> *addons;
static NSMutableDictionary<NSString *, NSString *> *remembered;   // track URI -> path
static dispatch_queue_t storeQueue;
static NSString *temporary;

@interface SGFakePlayer : NSObject
@property (nonatomic) NSInteger pauses, resumes;
@end
@implementation SGFakePlayer
- (id)pause:(id)options { self.pauses++; playing.isPaused = YES; playing.isPlaying = NO; return nil; }
- (id)resume:(id)options { self.resumes++; playing.isPaused = NO; playing.isPlaying = YES; return nil; }
@end
static SGFakePlayer *player;
static SGAddon *busy;   // client() rests it; pipeline() finds it resting

BOOL SGFlag(NSString *key, BOOL fallback) { return prefs[key] ? prefs[key].boolValue : fallback; }
NSInteger SGInt(NSString *key, NSInteger fallback) { return prefs[key] ? prefs[key].integerValue : fallback; }
NSURL *SGDataRoot(NSSearchPathDirectory directory) {
    return [NSURL fileURLWithPath:[temporary stringByAppendingPathComponent:directory == NSCachesDirectory ? @"caches" : @"support"] isDirectory:YES];
}
NSString *SGURIString(id uri) { return [uri isKindOfClass:NSString.class] ? uri : nil; }
NSArray<SPTPlayerTrack *> *SGPlayerUpcomingTracks(SPTPlayerState *state, NSUInteger limit) { return @[]; }
id SGPlayerInstance(void) { return player; }
SPTPlayerState *SGPlayerState(void) { return playing; }
BOOL SGPlayerPlaybackIsRemote(void) { return NO; }
NSArray<SGAddon *> *SGAddonsLoad(void) { return addons; }
dispatch_queue_t SGLosslessStoreQueue(void) { return storeQueue; }
NSString *SGLosslessStoreDirectory(void) {
    NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *path = [documents stringByAppendingPathComponent:@"Lossless"];
    [NSFileManager.defaultManager createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:NULL];
    return path;
}
NSString *SGLosslessStoreFile(NSString *uri, NSString *title, double duration) { return remembered[uri]; }
BOOL SGLosslessStoreHas(NSString *uri, NSString *title) { return remembered[uri] != nil; }
BOOL SGLosslessStoreRemember(NSString *uri, NSString *path) {
    HARNESS_CHECK(!NSThread.isMainThread);
    dispatch_sync(dispatch_get_main_queue(), ^{ remembered[uri] = path; });
    return YES;
}

#pragma mark - helpers

static void spin(double seconds, BOOL (^done)(void)) {
    double until = CFAbsoluteTimeGetCurrent() + seconds;
    while (!done() && CFAbsoluteTimeGetCurrent() < until) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
}

static BOOL logged(NSString *text) {
    for (NSString *line in SGAddonLogLines()) if ([line containsString:text]) return YES;
    return NO;
}

#define LOGGED(text) do { if (!logged(text)) HARNESS_FAIL(@"no log line with \"%@\"", text); } while (0)

static SGAddon *addon(NSString *name, NSString *url) {
    SGAddon *made = [SGAddon new];
    made.identifier = NSUUID.UUID.UUIDString;
    made.name = name;
    made.url = SGAddonNormalizeBase(url);
    made.enabled = YES;
    HARNESS_CHECK(made.url != nil);
    return made;
}

static NSDictionary *row(NSString *title, NSString *artist, double duration) {
    return @{@"id": title, @"title": title, @"artist": artist, @"duration": @(duration)};
}

static NSArray<NSString *> *titles(NSArray<NSDictionary *> *rows) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *entry in rows) [out addObject:entry[@"title"]];
    return out;
}

#pragma mark - checks

static void matcher(void) {
    NSArray *queries = SGAddonQueries(@"Paniyon Sa (From \"Satyamev Jayate\")", @"Atif Aslam, Tulsi Kumar");
    HARNESS_CHECK([queries isEqualToArray:(@[@"paniyon sa atif aslam", @"paniyon sa"])]);
    queries = SGAddonQueries(@"Kannaana Kanne - கண்ணான கண்ணே", @"Sid Sriram");
    HARNESS_CHECK([queries containsObject:@"kannaana kanne sid sriram"]);
    HARNESS_CHECK([queries containsObject:@"கண்ணான கண்ணே"]);

    NSArray *rows = @[row(@"What Goes Around... Comes Around (Live)", @"Justin Timberlake", 448),
                      row(@"What Goes Around...Comes Around", @"Someone Else", 448),
                      row(@"What Goes Around... Comes Around", @"Justin Timberlake", 460),
                      row(@"What Goes Around…Comes Around - Radio Edit", @"Justin Timberlake", 449),
                      row(@"What Goes Around...Comes Around", @"Justin Timberlake", 449)];
    // The live take, another artist's song and a cut 12 s longer are other recordings; a radio edit is the release.
    NSArray *ranked = titles(SGAddonRanked(rows, @"What Goes Around.../...Comes Around", @"Justin Timberlake", 448, 3));
    HARNESS_CHECK([ranked isEqualToArray:(@[@"What Goes Around…Comes Around - Radio Edit", @"What Goes Around...Comes Around"])]);

    // A duet's partial credit is the same recording; a cover is not; either script's half of the title matches, and
    // an artist credited in the other script is no evidence against.
    rows = @[row(@"Kannaana Kanne", @"Sid Sriram, D. Imman", 270), row(@"Kannaana Kanne (Cover)", @"Sid Sriram", 270),
             row(@"கண்ணான கண்ணே", @"சித் ஸ்ரீராம்", 271), row(@"Kannaana Kanne", @"Another Singer", 300)];
    ranked = titles(SGAddonRanked(rows, @"Kannaana Kanne - கண்ணான கண்ணே", @"Sid Sriram", 270, 3));
    HARNESS_CHECK([ranked isEqualToArray:(@[@"Kannaana Kanne", @"கண்ணான கண்ணே"])]);

    HARNESS_CHECK([SGAddonNormalizeBase(@" https://host.example/tok3n/manifest.json/ ") isEqualToString:@"https://host.example/tok3n"]);
    HARNESS_CHECK(SGAddonNormalizeBase(@"ftp://host.example/x") == nil);
    HARNESS_CHECK([SGAddonRedact(@"https://host.example/tok3n") isEqualToString:@"https://host.example/***"]);
    HARNESS_CHECK([SGAddonClock(225) isEqualToString:@"3:45"]);
}

static void client(NSString *base) {
    busy = addon(@"Busy Mock", [base stringByAppendingString:@"/busy/manifest.json"]);
    SGAddonClient *busyClient = [SGAddonClient clientFor:busy];
    __block SGAddonAnswer answer = SGAddonAnswerFound;
    __block NSString *reason = nil;
    __block BOOL answered = NO;
    [busyClient search:@"anything" title:@"" artist:@"" done:^(NSArray<NSDictionary *> *rows, SGAddonAnswer a, NSString *why) {
        dispatch_async(dispatch_get_main_queue(), ^{ answer = a; reason = why; answered = YES; });
    }];
    spin(25, ^BOOL { return answered; });
    HARNESS_CHECK(answered && answer == SGAddonAnswerFailed);
    NSDate *rest = busyClient.restingUntil;
    HARNESS_CHECK(rest != nil && rest.timeIntervalSinceNow > 170);   // Retry-After: 1 is raised to the 3 minute floor
    answered = NO;
    [busyClient search:@"anything" title:@"" artist:@"" done:^(NSArray<NSDictionary *> *rows, SGAddonAnswer a, NSString *why) {
        dispatch_async(dispatch_get_main_queue(), ^{ answer = a; reason = why; answered = YES; });
    }];
    spin(5, ^BOOL { return answered; });
    HARNESS_CHECK(answered && answer == SGAddonAnswerFailed && [reason hasPrefix:@"resting"]);
    NSData *count = [NSData dataWithContentsOfURL:[NSURL URLWithString:[base stringByAppendingString:@"/busy/count"]]];
    NSDictionary *counted = count ? [NSJSONSerialization JSONObjectWithData:count options:0 error:NULL] : nil;
    HARNESS_CHECK([counted[@"searches"] integerValue] == 1);   // resting: the second search never left the phone
    LOGGED(@"said too many requests");

    SGAddon *good = addon(@"Good Mock", [base stringByAppendingString:@"/good"]);
    __block NSDictionary *manifest = nil;
    answered = NO;
    [[SGAddonClient clientFor:good] manifest:^(NSDictionary *found, NSString *error) {
        dispatch_async(dispatch_get_main_queue(), ^{ manifest = found; answered = YES; });
    }];
    spin(10, ^BOOL { return answered; });
    HARNESS_CHECK([manifest[@"name"] isEqualToString:@"Good Mock"]);

    __block NSHTTPURLResponse *probed = nil;
    __block NSData *head = nil;
    answered = NO;
    [SGAddonTransfers.shared probe:[NSURL URLWithString:[base stringByAppendingString:@"/files/song.flac"]] cellular:YES
                              done:^(NSHTTPURLResponse *response, NSData *data, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{ probed = response; head = data; answered = YES; });
    }];
    spin(10, ^BOOL { return answered; });
    HARNESS_CHECK(probed.statusCode == 206 && head.length == 16384);
    NSNumber *size = [NSFileManager.defaultManager attributesOfItemAtPath:[temporary stringByAppendingPathComponent:@"song.flac"] error:NULL][NSFileSize];
    HARNESS_CHECK(SGAddonTotalLength(probed) == size.longLongValue);
}

static SPTPlayerState *song(NSString *uri, NSString *title, double duration) {
    SPTPlayerTrack *track = [SPTPlayerTrack new];
    track.URI = uri;
    track.trackTitle = title;
    track.artistName = @"Harness Band";
    SPTPlayerState *state = [SPTPlayerState new];
    state.track = track;
    state.duration = duration;
    state.position = 0.5;
    state.isPlaying = YES;
    return state;
}

static void pipeline(NSString *base) {
    // The busy add-on is still resting from client(); the empty one and its backup copy share a host.
    addons = @[busy,
               addon(@"Empty Mock", [[base stringByReplacingOccurrencesOfString:@"127.0.0.1" withString:@"localhost"] stringByAppendingString:@"/empty"]),
               addon(@"Empty Backup", [[base stringByReplacingOccurrencesOfString:@"127.0.0.1" withString:@"localhost"] stringByAppendingString:@"/empty"]),
               addon(@"Good Mock", [base stringByAppendingString:@"/good"])];
    prefs[SGKeyLosslessAddons] = @YES;
    prefs[SGKeyLosslessAddonsStart] = @1;   // Wait for lossless
    prefs[SGKeyLosslessAddonsWait] = @30;
    player = [SGFakePlayer new];

    playing = song(@"spotify:track:test", @"Test Song", 20);
    SGLosslessAddonsReconcile(playing);
    spin(60, ^BOOL { return remembered[@"spotify:track:test"] != nil && player.resumes > 0; });
    NSString *path = remembered[@"spotify:track:test"];
    if (!path) HARNESS_FAIL(@"no file handed over; log:\n%@", [SGAddonLogLines() componentsJoinedByString:@"\n"]);
    HARNESS_CHECK([path hasSuffix:@".flac"] && [NSFileManager.defaultManager fileExistsAtPath:path]);
    HARNESS_CHECK(player.pauses == 1 && player.resumes == 1 && playing.isPlaying);
    LOGGED(@"is resting after too many requests");
    LOGGED(@"Empty Backup (backup) not asked");
    LOGGED(@"Good Mock matched 'Test Song' by Harness Band (0:20)");
    LOGGED(@"sent its first bytes");
    LOGGED(@"saved 'Test Song' from Good Mock: FLAC");
    LOGGED(@"Wait for lossless: paused 'Test Song'");
    LOGGED(@"Wait for lossless: playing 'Test Song'");

    // The same song again: its file is there, nothing is asked.
    NSUInteger lines = SGAddonLogLines().count;
    SGLosslessAddonsReconcile(playing);
    spin(2, ^BOOL { return NO; });
    HARNESS_CHECK(SGAddonLogLines().count == lines);

    // A "lossless" file of 20 s for a 2 minute song is a padded preview.
    prefs[SGKeyLosslessAddonsStart] = @0;
    playing = song(@"spotify:track:preview", @"Preview Song", 120);
    SGLosslessAddonsReconcile(playing);
    spin(30, ^BOOL { return logged(@"no add-on has 'Preview Song'"); });
    LOGGED(@"Fake-lossless check: skipped a FLAC copy");
    HARNESS_CHECK(remembered[@"spotify:track:preview"] == nil);
    HARNESS_CHECK(player.pauses == 1);

    // The coordinator gave up lining the file up: it goes, and the song is left alone.
    SGLosslessAddonsFileFailed(@"spotify:track:test", path);
    spin(10, ^BOOL { return ![NSFileManager.defaultManager fileExistsAtPath:path]; });
    HARNESS_CHECK(![NSFileManager.defaultManager fileExistsAtPath:path]);
    LOGGED(@"doesn't sound like what Spotify plays");
}

int main(int argc, char **argv) {
    @autoreleasepool {
        NSString *base = NSProcessInfo.processInfo.environment[@"LOSSLESS_ADDONS_MOCK"];
        temporary = NSProcessInfo.processInfo.environment[@"LOSSLESS_ADDONS_TMP"];
        if (!base.length || !temporary.length) HARNESS_FAIL(@"run through check.sh");
        prefs = [NSMutableDictionary dictionary];
        remembered = [NSMutableDictionary dictionary];
        storeQueue = dispatch_queue_create("harness.lossless.store", DISPATCH_QUEUE_SERIAL);
        matcher();
        client(base);
        pipeline(base);
        printf("lossless add-ons: all checks passed\n");
    }
    return 0;
}
