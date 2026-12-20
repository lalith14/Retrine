#import "SGAddonTransfers.h"

static const NSUInteger kProbeBytes = 16 * 1024;

@interface SGAddonTransfer : NSObject
@property (nonatomic) BOOL probe;
@property (nonatomic, strong) NSMutableData *head;
@property (nonatomic, strong) NSURL *destination;
@property (nonatomic, strong) NSHTTPURLResponse *response;
@property (nonatomic, strong) NSError *moveError;
@property (nonatomic) BOOL moved;
@property (nonatomic, copy) void (^probed)(NSHTTPURLResponse *, NSData *, NSError *);
@property (nonatomic, copy) void (^downloaded)(NSHTTPURLResponse *, NSError *);
@end
@implementation SGAddonTransfer
@end

@interface SGAddonTransfers () <NSURLSessionDataDelegate, NSURLSessionDownloadDelegate>
@end

@implementation SGAddonTransfers {
    NSURLSession *_session;
    NSLock *_lock;
    NSMutableDictionary<NSNumber *, SGAddonTransfer *> *_transfers;
}

+ (instancetype)shared {
    static SGAddonTransfers *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [SGAddonTransfers new]; });
    return shared;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _lock = [NSLock new];
    _transfers = [NSMutableDictionary dictionary];
    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.timeoutIntervalForRequest = 30;
    config.timeoutIntervalForResource = 15 * 60;
    config.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    NSOperationQueue *queue = [NSOperationQueue new];
    queue.maxConcurrentOperationCount = 1;
    queue.name = @"spotifyglass.lossless.addons.transfers";
    // The session keeps its delegate until invalidated; this object lives for the launch.
    _session = [NSURLSession sessionWithConfiguration:config delegate:self delegateQueue:queue];
    return self;
}

- (void)keep:(SGAddonTransfer *)transfer for:(NSURLSessionTask *)task {
    [_lock lock];
    _transfers[@(task.taskIdentifier)] = transfer;
    [_lock unlock];
}

- (SGAddonTransfer *)transferFor:(NSURLSessionTask *)task remove:(BOOL)remove {
    [_lock lock];
    SGAddonTransfer *transfer = _transfers[@(task.taskIdentifier)];
    if (remove) [_transfers removeObjectForKey:@(task.taskIdentifier)];
    [_lock unlock];
    return transfer;
}

- (NSURLSessionTask *)probe:(NSURL *)url cellular:(BOOL)cellular
                       done:(void (^)(NSHTTPURLResponse *, NSData *, NSError *))done {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    [request setValue:[NSString stringWithFormat:@"bytes=0-%lu", (unsigned long)(kProbeBytes - 1)] forHTTPHeaderField:@"Range"];
    request.allowsCellularAccess = cellular;
    request.timeoutInterval = 10;
    NSURLSessionDataTask *task = [_session dataTaskWithRequest:request];
    SGAddonTransfer *transfer = [SGAddonTransfer new];
    transfer.probe = YES;
    transfer.head = [NSMutableData data];
    transfer.probed = done;
    [self keep:transfer for:task];
    [task resume];
    return task;
}

- (NSURLSessionTask *)download:(NSURL *)url to:(NSURL *)destination cellular:(BOOL)cellular
                          done:(void (^)(NSHTTPURLResponse *, NSError *))done {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.allowsCellularAccess = cellular;
    NSURLSessionDownloadTask *task = [_session downloadTaskWithRequest:request];
    SGAddonTransfer *transfer = [SGAddonTransfer new];
    transfer.destination = destination;
    transfer.downloaded = done;
    [self keep:transfer for:task];
    [task resume];
    return task;
}

#pragma mark - delegate

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    SGAddonTransfer *transfer = [self transferFor:task remove:NO];
    transfer.response = [response isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)response : nil;
    NSInteger status = transfer.response.statusCode;
    completionHandler(status >= 200 && status < 300 ? NSURLSessionResponseAllow : NSURLSessionResponseCancel);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    SGAddonTransfer *transfer = [self transferFor:task remove:NO];
    if (!transfer.probe) return;
    [transfer.head appendData:data];
    // A server that ignores the range would send the whole song: stop at what the check needs.
    if (transfer.head.length >= kProbeBytes) [task cancel];
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)task didFinishDownloadingToURL:(NSURL *)location {
    SGAddonTransfer *transfer = [self transferFor:task remove:NO];
    if (!transfer.destination) return;
    transfer.response = [task.response isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)task.response : nil;
    NSInteger status = transfer.response.statusCode;
    if (status < 200 || status >= 300) return;
    // The file at `location` is gone once this returns.
    NSFileManager *files = NSFileManager.defaultManager;
    [files removeItemAtURL:transfer.destination error:NULL];
    [files createDirectoryAtURL:transfer.destination.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:NULL];
    NSError *error = nil;
    transfer.moved = [files moveItemAtURL:location toURL:transfer.destination error:&error];
    transfer.moveError = error;
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    SGAddonTransfer *transfer = [self transferFor:task remove:YES];
    if (!transfer) return;
    NSHTTPURLResponse *response = transfer.response ?: ([task.response isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)task.response : nil);
    if (transfer.probe) {
        BOOL enough = transfer.head.length >= kProbeBytes;
        BOOL cancelledHere = [error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled && enough;
        NSError *failure = cancelledHere ? nil : error;
        NSInteger status = response.statusCode;
        if (response && (status < 200 || status >= 300)) {
            failure = [NSError errorWithDomain:@"spotifyglass.lossless.addons" code:status
                                      userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"HTTP %ld", (long)status]}];
        }
        transfer.probed(failure ? nil : response, transfer.head, failure);
        return;
    }
    NSError *failure = error;
    NSInteger status = response.statusCode;
    if (!failure && (status < 200 || status >= 300)) {
        failure = [NSError errorWithDomain:@"spotifyglass.lossless.addons" code:status
                                  userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"HTTP %ld", (long)status]}];
    }
    if (!failure && !transfer.moved) {
        failure = transfer.moveError ?: [NSError errorWithDomain:@"spotifyglass.lossless.addons" code:-1
                                                        userInfo:@{NSLocalizedDescriptionKey: @"the download could not be kept"}];
    }
    transfer.downloaded(failure ? nil : response, failure);
}

@end

long long SGAddonTotalLength(NSHTTPURLResponse *response) {
    NSString *range = [response valueForHTTPHeaderField:@"Content-Range"];
    NSRange slash = range ? [range rangeOfString:@"/" options:NSBackwardsSearch] : NSMakeRange(NSNotFound, 0);
    if (slash.location != NSNotFound) {
        long long total = [[range substringFromIndex:slash.location + 1] longLongValue];
        if (total > 0) return total;
    }
    if (response.statusCode == 200 && response.expectedContentLength > 0) return response.expectedContentLength;
    return 0;
}
