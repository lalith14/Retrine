// One add-on server and every question asked of it: BitChord's AddonClient.swift, with lalith14's fork's rest after
// "too many requests". Three GETs answering JSON: /manifest.json, /search and /stream/{id}.
#import <Foundation/Foundation.h>
#import "SGAddonInternal.h"

typedef NS_ENUM(NSInteger, SGAddonAnswer) {
    SGAddonAnswerFound,
    // The add-on answered and does not have it (404, an empty answer): later copies of the same add-on would say the
    // same.
    SGAddonAnswerMiss,
    // It could not answer: refused, a server error, unreachable, timed out or resting after a rate limit. The song goes
    // on to the next add-on, a backup copy of this one included.
    SGAddonAnswerFailed,
};

@interface SGAddonClient : NSObject
// One per add-on address for the launch, so a rest outlives the song that started it. Any thread.
+ (instancetype)clientFor:(SGAddon *)addon;
@property (nonatomic, readonly) SGAddon *addon;
// Until when this add-on asked to be left alone (its last 429), nil once that has passed.
@property (nonatomic, readonly) NSDate *restingUntil;
// Every request also goes over mobile data unless this is NO.
@property (atomic) BOOL cellular;
// The callbacks run on a background queue.
- (void)manifest:(void (^)(NSDictionary *manifest, NSString *error))done;
- (void)search:(NSString *)query title:(NSString *)title artist:(NSString *)artist
          done:(void (^)(NSArray<NSDictionary *> *rows, SGAddonAnswer answer, NSString *why))done;
- (void)stream:(NSString *)trackId done:(void (^)(NSDictionary *stream, SGAddonAnswer answer, NSString *why))done;
// The session every add-on request and download goes through.
+ (NSURLSession *)session;
@end
