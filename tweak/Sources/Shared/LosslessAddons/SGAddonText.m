// The add-on module's small shared pieces: the add-on itself, addresses, the log and times.
#import "SGAddonInternal.h"
#import "Core/SGLog.h"

@implementation SGAddon
- (NSString *)host {
    NSString *host = [NSURL URLWithString:self.url].host.lowercaseString;
    return host.length ? host : @"?";
}
@end

NSString *SGAddonNormalizeBase(NSString *raw) {
    NSMutableCharacterSet *around = [NSCharacterSet.whitespaceAndNewlineCharacterSet mutableCopy];
    [around addCharactersInString:@"\"'“”‘’<>"];
    NSString *text = [raw stringByTrimmingCharactersInSet:around];
    while ([text hasSuffix:@"/"]) text = [text substringToIndex:text.length - 1];
    NSRange slash = [text rangeOfString:@"/" options:NSBackwardsSearch];
    if (slash.location != NSNotFound && [text containsString:@"://"]) {
        NSString *last = [text substringFromIndex:slash.location + 1];
        if ([last.lowercaseString hasSuffix:@".json"] && slash.location > [text rangeOfString:@"://"].location + 2)
            text = [text substringToIndex:slash.location];
    }
    while ([text hasSuffix:@"/"]) text = [text substringToIndex:text.length - 1];
    NSURLComponents *components = [NSURLComponents componentsWithString:text];
    NSString *scheme = components.scheme.lowercaseString;
    if (!([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"]) || !components.host.length) return nil;
    if ([text rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location != NSNotFound) return nil;
    return text;
}

NSString *SGAddonRedact(NSString *url) {
    NSURL *parsed = [NSURL URLWithString:url];
    if (!parsed.scheme.length || !parsed.host.length) return @"***";
    return [NSString stringWithFormat:@"%@://%@/***", parsed.scheme, parsed.host];
}

#pragma mark - log

static const NSUInteger kLogLines = 400;
static NSMutableArray<NSString *> *sg_log;   // under logLock()

static NSLock *logLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

void SGAddonLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    SGLog(@"lossless add-ons: %@", line);
    static NSDateFormatter *clock;
    [logLock() lock];
    if (!clock) {
        clock = [NSDateFormatter new];
        clock.dateFormat = @"HH:mm:ss.SSS";
        clock.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    }
    if (!sg_log) sg_log = [NSMutableArray array];
    [sg_log addObject:[NSString stringWithFormat:@"%@ %@", [clock stringFromDate:NSDate.date], line]];
    if (sg_log.count > kLogLines) [sg_log removeObjectsInRange:NSMakeRange(0, sg_log.count - kLogLines)];
    [logLock() unlock];
}

NSArray<NSString *> *SGAddonLogLines(void) {
    [logLock() lock];
    NSArray<NSString *> *lines = sg_log ? [sg_log copy] : @[];
    [logLock() unlock];
    return lines;
}

void SGAddonLogClear(void) {
    [logLock() lock];
    [sg_log removeAllObjects];
    [logLock() unlock];
}

NSString *SGAddonClock(double seconds) {
    long whole = (long)llround(MAX(0, seconds));
    return [NSString stringWithFormat:@"%ld:%02ld", whole / 60, whole % 60];
}

NSString *SGAddonTimeOfDay(NSDate *date) {
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.dateFormat = @"HH:mm";
    return [formatter stringFromDate:date];
}

long SGAddonMs(double start) {
    return (long)llround((CFAbsoluteTimeGetCurrent() - start) * 1000);
}
