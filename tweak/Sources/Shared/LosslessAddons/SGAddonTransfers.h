// The two transfers made from a stream address an add-on gives: the first bytes, to prove the address answers with
// FLAC or ALAC and to read the file's whole size before any of it is downloaded, and the download itself.
#import <Foundation/Foundation.h>

@interface SGAddonTransfers : NSObject
+ (instancetype)shared;
// Asks for the first 16 KB. `response` is nil on failure. Background queue.
- (NSURLSessionTask *)probe:(NSURL *)url cellular:(BOOL)cellular
                       done:(void (^)(NSHTTPURLResponse *response, NSData *head, NSError *error))done;
// Downloads into `destination` (replaced). Background queue.
- (NSURLSessionTask *)download:(NSURL *)url to:(NSURL *)destination cellular:(BOOL)cellular
                          done:(void (^)(NSHTTPURLResponse *response, NSError *error))done;
@end

// The whole file's length from a ranged answer's Content-Range (bytes 0-16383/6212098) or a whole answer's
// Content-Length; 0 when neither says.
long long SGAddonTotalLength(NSHTTPURLResponse *response);
